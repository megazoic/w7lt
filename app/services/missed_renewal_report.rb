require_relative '../../config/sequel'

module MemberTracker
  # READ-ONLY. Finds members whose membership has expired but who have no
  # mbr_renewals record (their own, or a family-unit mate's) around the
  # expiration date -- i.e. the renewal check most likely never picked them up.
  # For each one it gives hints about why. The check (RenewalCheck) reports a
  # member on the first run on or after expiration - RENEWAL_WINDOW days. Before
  # Dec 2026 it found members only through their latest dues payment, so the
  # hints also name the ways that older check missed people.
  #
  # Used by `rake mbr:find_missed_renewals`.
  class MissedRenewalReport
    Row = Struct.new(:member, :expires_on, :family_mbr_ids, :latest_dues,
                     :latest_dues_mbr_id, :hints, keyword_init: true)

    # A renewal date further than this from the latest dues payment date was
    # probably set some other way (member edit, renewal form, script, import).
    DATE_MISMATCH_DAYS = 45

    attr_reader :since, :days_before, :days_after, :today

    def initialize(since: nil, days_before: 30, days_after: 90, today: Date.today)
      @today       = today
      @since       = since || (today << 24)
      @days_before = days_before
      @days_after  = days_after
    end

    # Dates the renewal check (GET /a/mbr_renewal/1st_notice or the API
    # equivalent) completed, oldest first.
    def renewal_check_dates
      @renewal_check_dates ||= begin
        action_id = Action.get_action_id('mbr_renew_check')
        DB[:logs].where(action_id: action_id).order(:ts).select_map(:ts).map(&:to_date)
      end
    end

    def last_check_date
      renewal_check_dates.last
    end

    # Stretches of more than min_days between consecutive checks, from `since`
    # onward, plus the time since the last check.
    def check_gaps(min_days: 30)
      dates = renewal_check_dates.select { |d| d >= since - 365 }
      gaps = dates.each_cons(2).filter_map do |a, b|
        [a, b, (b - a).to_i] if (b - a) > min_days && b >= since
      end
      if last_check_date && (today - last_check_date) > min_days
        gaps << [last_check_date, nil, (today - last_check_date).to_i]
      end
      gaps
    end

    def rows
      @rows ||= candidates.filter_map { |m| build_row(m) }
                          .sort_by { |r| r.expires_on }
    end

    private

    def dues_type_id
      @dues_type_id ||= PaymentType.getID('Dues')
    end

    def family_type_id
      @family_type_id ||= UnitType.getID('family')
    end

    # Expired the same way member show decides it: "Current" means
    # renewal_date + 1 year is after today. The SQL bounds are loose; the exact
    # test is in build_row.
    def candidates
      hi = today - 364
      lo = since - 367
      DB[:members]
        .exclude(mbrship_renewal_date: nil)
        .exclude(mbr_type: %w[honorary lifetime])
        .where { (mbrship_renewal_date < hi) & (mbrship_renewal_date >= lo) }
        .order(:id)
        .all
    end

    def build_row(m)
      renewal_on = m[:mbrship_renewal_date].to_date
      expires_on = renewal_on.next_year
      return nil if expires_on > today || expires_on < since

      fam_ids = family_member_ids(m[:id])
      return nil if renewal_records_near?(fam_ids, expires_on)

      dues = DB[:payments].where(mbr_id: fam_ids, payment_type_id: dues_type_id)
                          .reverse_order(:ts).select(:mbr_id, :ts).first

      Row.new(member: m, expires_on: expires_on, family_mbr_ids: fam_ids - [m[:id]],
              latest_dues: dues && dues[:ts], latest_dues_mbr_id: dues && dues[:mbr_id],
              hints: hints_for(m, renewal_on, expires_on, fam_ids, dues))
    end

    # The member plus everyone sharing a family unit with them. Only one family
    # member (the latest dues payer) gets reminded, so a renewal record on any
    # of them counts.
    def family_member_ids(mbr_id)
      return [mbr_id] if family_type_id.to_s.empty?
      unit_ids = DB[:members_units].join(:units, id: :unit_id)
                                   .where(mbr_id: mbr_id, unit_type_id: family_type_id)
                                   .select_map(Sequel[:units][:id])
      return [mbr_id] if unit_ids.empty?
      ([mbr_id] + DB[:members_units].where(unit_id: unit_ids).select_map(:mbr_id)).uniq.sort
    end

    def renewal_records_near?(mbr_ids, expires_on)
      from = expires_on - days_before
      to   = expires_on + days_after + 1
      DB[:mbr_renewals].where(mbr_id: mbr_ids).where { (ts >= from) & (ts < to) }.count > 0
    end

    def hints_for(m, renewal_on, expires_on, fam_ids, dues)
      hints = []
      if m[:mbrship_renewal_halt]
        hints << "renewal reminders halted (mbrship_renewal_halt = true); the check skips this member"
      end
      if m[:mbrship_renewal_contacts].to_i >= 2
        hints << "mbrship_renewal_contacts = #{m[:mbrship_renewal_contacts]}; the check skips members " \
                 "with 2+ contacts, and only a dues payment resets the counter"
      end
      return hints unless hints.empty?

      due_check_on = expires_on - MbrRenewal::RENEWAL_WINDOW
      if last_check_date.nil? || last_check_date < due_check_on
        return hints << "not reached yet: the check reports this member on the first run on or after " \
                        "#{due_check_on}; last run was #{last_check_date || 'never'}"
      end
      if m[:mbrship_renewal_active]
        return hints << "mbrship_renewal_active = true: a check did report this member, but no renewal " \
                        "record was entered. The check reports each member only once, so if its output " \
                        "wasn't acted on, the member is never reported again"
      end

      # Covered by a check but not reported: before the Dec 2026 rewrite, the
      # check found members only through their latest dues payment.
      old = "the pre-Dec-2026 check found members only through their latest dues payment"
      if dues.nil?
        return hints << "no dues payment on record#{fam_ids.size > 1 ? ' for anyone in the family unit' : ''}; " \
                        "#{old}, so it never saw this member"
      end
      pay_on = dues[:ts].to_date
      gap = (renewal_on - pay_on).to_i
      if gap > 0 && gap <= DATE_MISMATCH_DAYS
        hints << "renewed early: the renewal date is #{gap} days after the dues payment; #{old} and " \
                 "dropped early renewers as already renewed"
      elsif gap.abs > DATE_MISMATCH_DAYS
        hints << "renewal date #{renewal_on} is #{gap.abs} days #{gap > 0 ? 'after' : 'before'} the latest " \
                 "dues payment (#{pay_on}), so it was set some other way; #{old}"
      end
      if dues[:mbr_id] != m[:id]
        hints << "family: latest dues were paid by member ##{dues[:mbr_id]}; any renewal record for the " \
                 "family would be on that member"
      end
      if hints.empty?
        hints << "a check on or after #{due_check_on} should have reported this member, and nothing " \
                 "above explains why it didn't; look at this member by hand (rake mbr:itemize_records)"
      end
      hints
    end
  end
end
