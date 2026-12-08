require_relative '../../config/sequel'

module MemberTracker
  # The 1st-notice renewal check (GET /a/mbr_renewal/1st_notice).
  #
  # Reports every member whose membership expires after (last check +
  # RENEWAL_WINDOW) and on or before (today + RENEWAL_WINDOW). Expiration is
  # renewal date + 1 year, the same date the member page uses for Current /
  # Not Current. Each run starts where the previous one ended, so every member
  # is reported exactly once, about RENEWAL_WINDOW days before expiring,
  # however far apart the checks are run.
  #
  # The renewal date is the only input. A dues payment made up to
  # RENEW_TOO_EARLY days early moves the renewal date forward one year from the
  # old date (MbrRenewal.getNewMbrshipRenewalDate), so early renewers keep
  # their anniversary and simply aren't due yet. The check never changes a
  # renewal date.
  #
  # Family units get one entry, sent to one member of the unit; the others are
  # listed in family_mbr_ids.
  #
  # Writes, in one transaction: mbrship_renewal_active = true for each reported
  # member, a 'missing email' renewal record for each one with no usable email,
  # and the mbr_renew_check log that marks where the next run starts.
  class RenewalCheck
    Result = Struct.new(:status, :expiring_after, :expiring_through, :entries, keyword_init: true)

    def self.run(auth_user_id, today: Date.today)
      new(auth_user_id, today).run
    end

    def initialize(auth_user_id, today)
      @auth_user_id = auth_user_id
      @today        = today
    end

    def run
      last = last_check_date
      return Result.new(status: :error) if last && last > @today
      return Result.new(status: :wait)  if last == @today

      # No earlier check: report only members not yet expired.
      after   = last ? last + MbrRenewal::RENEWAL_WINDOW : @today
      through = @today + MbrRenewal::RENEWAL_WINDOW
      entries = one_per_family(due_members(after, through))

      DB.transaction do
        entries.each { |e| record(e) }
        # @today is only ever not Date.today in specs simulating runs on other days
        ts = @today == Date.today ? Time.now : @today.to_time
        Log.new(a_user_id: @auth_user_id, ts: ts,
                action_id: Action.get_action_id('mbr_renew_check'),
                notes: "renewal check: #{entries.size} reported, expiring #{after + 1} through #{through}").save
      end
      Result.new(status: :ok, expiring_after: after, expiring_through: through, entries: entries)
    end

    # Usable for a reminder: present, an address, not a known placeholder, and
    # not marked bogus.
    def self.usable_email?(member)
      e = member[:email].to_s.strip
      !e.empty? && e.include?('@') && !member[:email_bogus] &&
        !Member::EXCLUDED_PLACEHOLDER_EMAILS.include?(e.upcase)
    end

    private

    def last_check_date
      log = DB[:logs].where(action_id: Action.get_action_id('mbr_renew_check')).reverse_order(:ts).first
      log && log[:ts].to_date
    end

    def due_members(after, through)
      # Loose SQL bounds; the exact test is on the expiration date below.
      lo = after.prev_year - 2
      hi = through.prev_year + 2
      DB[:members]
        .where { (mbrship_renewal_date >= lo) & (mbrship_renewal_date < hi) }
        .where(mbrship_renewal_halt: false)
        .where { mbrship_renewal_contacts < 2 }
        .exclude(mbr_type: %w[honorary lifetime])
        .order(:id)
        .all
        .select do |m|
          expires = m[:mbrship_renewal_date].to_date.next_year
          expires > after && expires <= through
        end
    end

    # Groups due members who share a family unit and picks one to remind: one
    # with a usable email first, then the latest dues payer, then lowest id.
    def one_per_family(members)
      return [] if members.empty?
      ids     = members.map { |m| m[:id] }
      unit_of = family_unit_by_member(ids)
      latest  = DB[:payments].where(mbr_id: ids, payment_type_id: PaymentType.getID('Dues'))
                             .group(:mbr_id).select(:mbr_id, Sequel.function(:max, :ts).as(:latest))
                             .to_hash(:mbr_id, :latest)

      groups = members.group_by { |m| unit_of[m[:id]] ? [:unit, unit_of[m[:id]]] : [:member, m[:id]] }
      groups.values.map do |group|
        rep = group.min_by do |m|
          [self.class.usable_email?(m) ? 0 : 1, -(latest[m[:id]]&.to_time&.to_i || 0), m[:id]]
        end
        entry(rep, group.map { |m| m[:id] } - [rep[:id]])
      end.sort_by { |e| [e[:expires_on], e[:mbr_id]] }
    end

    def family_unit_by_member(ids)
      fam_type = UnitType.getID('family')
      return {} if fam_type.to_s.empty?
      DB[:members_units].join(:units, id: :unit_id)
                        .where(mbr_id: ids, unit_type_id: fam_type)
                        .order(:unit_id)
                        .select(:mbr_id, :unit_id).all
                        .each_with_object({}) { |r, h| h[r[:mbr_id]] ||= r[:unit_id] }
    end

    def entry(m, family_ids)
      { mbr_id: m[:id], fname: m[:fname], lname: m[:lname], callsign: m[:callsign],
        email: m[:email], mbr_type: m[:mbr_type],
        mbrship_renewal_date: m[:mbrship_renewal_date].to_date,
        expires_on: m[:mbrship_renewal_date].to_date.next_year,
        missing_email: !self.class.usable_email?(m),
        family_mbr_ids: family_ids }
    end

    def record(e)
      DB[:members].where(id: e[:mbr_id]).update(mbrship_renewal_active: true)
      # The API route has no logged-in user, and mbr_renewals.a_user_id is NOT
      # NULL, so the missing-email record is only written from the admin route.
      return unless e[:missing_email] && @auth_user_id
      MbrRenewal.create(a_user_id: @auth_user_id, mbr_id: e[:mbr_id],
                        renewal_event_type_id: RenewalEventType.getID('missing email'),
                        notes: 'automated entry', ts: DateTime.now)
    end
  end
end
