require_relative '../../../app/api'

module MemberTracker
  RSpec.describe RenewalCheck, :db do
    let(:today)        { Date.today }
    let(:auth_uid)     { 22 }
    let(:check_action) { DB[:actions].where(type: 'mbr_renew_check').get(:id) }
    let(:admin_mbr_id) { DB[:auth_users].where(id: 22).get(:mbr_id) }
    let(:dues_type_id) { DB[:payment_types].where(type: 'Dues').get(:id) }

    # The suite seeds a check log dated today; replace it with our own history.
    before { DB[:logs].where(action_id: check_action).delete }

    def last_checked(on)
      create_log(mbr_id: admin_mbr_id, action_id: check_action, ts: on.to_time)
    end

    # A member whose membership expires on `on` (renewal date = on - 1 year).
    def expiring(on, **attrs)
      create_member({ mbr_type: 'full', mbrship_renewal_date: on.prev_year.to_time }.merge(attrs))
    end

    def run(on = today, uid: auth_uid)
      RenewalCheck.run(uid, today: on)
    end

    def reported_ids(result)
      result.entries.map { |e| e[:mbr_id] }
    end

    describe 'when it can run' do
      it 'waits if the check already ran today' do
        last_checked(today)
        expect(run.status).to eq(:wait)
      end

      it 'errors if the last check is dated in the future' do
        last_checked(today + 3)
        expect(run.status).to eq(:error)
      end
    end

    describe 'who is due' do
      before { last_checked(today - 10) }
      # previous run covered expirations through today + 4; this run covers
      # today + 5 .. today + 14

      it 'reports members expiring after the last run and up to 14 days out' do
        due      = expiring(today + 5)
        due_last = expiring(today + 14)
        covered  = expiring(today + 4)
        too_far  = expiring(today + 15)
        ids = reported_ids(run)
        expect(ids).to include(due.id, due_last.id)
        expect(ids).not_to include(covered.id, too_far.id)
      end

      it 'uses only the renewal date, ignoring when the last dues payment was made' do
        # paid 400 days ago, but the renewal date says due now: reported
        due = expiring(today + 7)
        create_payment(member: due, payment_type_id: dues_type_id, ts: (today - 400).to_time)
        # paid 10 days before the anniversary, renewal date moved on a year: not reported
        early = expiring(today + 7 + 365)
        create_payment(member: early, payment_type_id: dues_type_id, ts: (today - 358).to_time)
        ids = reported_ids(run)
        expect(ids).to include(due.id)
        expect(ids).not_to include(early.id)
      end

      it 'skips halted members, members at the contact limit, honorary and lifetime' do
        halted   = expiring(today + 7, mbrship_renewal_halt: true)
        maxed    = expiring(today + 7, mbrship_renewal_contacts: 2)
        honorary = expiring(today + 7, mbr_type: 'honorary')
        lifetime = expiring(today + 7, mbr_type: 'lifetime')
        expect(reported_ids(run)).not_to include(halted.id, maxed.id, honorary.id, lifetime.id)
      end

      it 'reports members with a time-of-day on their renewal date' do
        member = create_member(mbr_type: 'full',
                               mbrship_renewal_date: (today + 6).prev_year.to_time + (17 * 3600))
        expect(reported_ids(run)).to include(member.id)
      end
    end

    it 'with no earlier check, reports only members not yet expired' do
      expired = expiring(today - 1)
      due     = expiring(today + 3)
      ids = reported_ids(run)
      expect(ids).to include(due.id)
      expect(ids).not_to include(expired.id)
    end

    it 'reports every member exactly once across irregularly spaced runs' do
      start = today - 120
      last_checked(start)
      members = (1..130).step(3).map { |d| expiring(start + d) }
      reported = []
      [start + 1, start + 2, start + 30, start + 31, start + 95, start + 116].each do |day|
        reported.concat(reported_ids(run(day)))
      end
      # the check at `start` already covered expirations through start + 14; the
      # runs above cover everything after that through the last run day + 14
      expected = members.select { |m|
        expires = m.mbrship_renewal_date.to_date.next_year
        expires > start + 14 && expires <= start + 116 + 14
      }.map(&:id)
      expect(expected.size).to be > 30
      expect(reported.select { |id| members.map(&:id).include?(id) }).to match_array(expected)
    end

    describe 'family units' do
      def family(*members)
        ut_id = DB[:unit_types].where(type: 'family').get(:id) || create_unit_type(type: 'family').id
        unit = create_unit(unit_type: UnitType[ut_id])
        members.each { |m| unit.add_member(Member[m.id]) }
      end

      before { last_checked(today - 10) }

      it 'gives the family one entry, addressed to the latest dues payer' do
        a = expiring(today + 7, mbr_type: 'family')
        b = expiring(today + 7, mbr_type: 'family')
        family(a, b)
        create_payment(member: a, payment_type_id: dues_type_id, ts: (today - 400).to_time)
        create_payment(member: b, payment_type_id: dues_type_id, ts: (today - 358).to_time)
        entries = run.entries.select { |e| [a.id, b.id].include?(e[:mbr_id]) }
        expect(entries.size).to eq(1)
        expect(entries.first[:mbr_id]).to eq(b.id)
        expect(entries.first[:family_mbr_ids]).to eq([a.id])
      end

      it 'prefers a family member with a usable email over the payer' do
        payer = expiring(today + 7, mbr_type: 'family', email: Member::NO_EMAIL_PLACEHOLDER)
        other = expiring(today + 7, mbr_type: 'family')
        family(payer, other)
        create_payment(member: payer, payment_type_id: dues_type_id, ts: (today - 358).to_time)
        entry = run.entries.find { |e| [payer.id, other.id].include?(e[:mbr_id]) }
        expect(entry[:mbr_id]).to eq(other.id)
      end

      it 'does not error when no one in the family has a dues payment' do
        a = expiring(today + 7, mbr_type: 'family')
        b = expiring(today + 7, mbr_type: 'family')
        family(a, b)
        expect(run.entries.count { |e| [a.id, b.id].include?(e[:mbr_id]) }).to eq(1)
      end
    end

    describe 'what it writes' do
      before { last_checked(today - 10) }

      it 'marks reported members active and leaves their renewal date alone' do
        member = expiring(today + 7)
        before_date = Member[member.id].mbrship_renewal_date
        run
        expect(Member[member.id].mbrship_renewal_active).to be true
        expect(Member[member.id].mbrship_renewal_date).to eq(before_date)
      end

      it 'records the run so the next one starts after it' do
        run
        expect(DB[:logs].where(action_id: check_action).reverse_order(:ts).get(:ts).to_date).to eq(today)
        expect(run.status).to eq(:wait)
      end

      it "adds a 'missing email' record for members without a usable email" do
        missing_type = DB[:renewal_event_types].where(name: 'missing email').get(:id)
        placeholder = expiring(today + 7, email: Member::NO_EMAIL_PLACEHOLDER)
        bogus       = expiring(today + 7, email_bogus: true)
        fine        = expiring(today + 7)
        result = run
        flags = result.entries.to_h { |e| [e[:mbr_id], e[:missing_email]] }
        expect(flags.values_at(placeholder.id, bogus.id, fine.id)).to eq([true, true, false])
        expect(DB[:mbr_renewals].where(renewal_event_type_id: missing_type,
                                       mbr_id: [placeholder.id, bogus.id, fine.id]).select_map(:mbr_id))
          .to match_array([placeholder.id, bogus.id])
      end

      it "skips the 'missing email' record when there is no logged-in user (API route)" do
        member = expiring(today + 7, email: Member::NO_EMAIL_PLACEHOLDER)
        expect(reported_ids(run(uid: nil))).to include(member.id)
        expect(DB[:mbr_renewals].where(mbr_id: member.id).count).to eq(0)
      end
    end
  end
end
