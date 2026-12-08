require_relative '../../../app/api'

module MemberTracker
  RSpec.describe MissedRenewalReport, :db do
    let(:today)        { Date.today }
    let(:report)       { MissedRenewalReport.new(today: today) }
    let(:dues_type_id) { DB[:payment_types].where(type: 'Dues').get(:id) }

    # renewal date such that the membership expired `days_ago` days ago
    def renewal_for_expiry(days_ago)
      (today - days_ago).prev_year.to_time
    end

    def expired_member(days_ago: 60, **attrs)
      create_member({ mbr_type: 'full', mbrship_renewal_date: renewal_for_expiry(days_ago) }.merge(attrs))
    end

    def dues_payment(member, on:)
      create_payment(member: member, payment_type_id: dues_type_id, payment_amount: 25.0, ts: on.to_time)
    end

    def listed_ids
      report.rows.map { |r| r.member[:id] }
    end

    def row_for(member)
      report.rows.find { |r| r.member[:id] == member.id }
    end

    it 'lists an expired member with no renewal records' do
      member = expired_member
      expect(listed_ids).to include(member.id)
    end

    it 'skips an expired member with a renewal record near the expiration' do
      member = expired_member(days_ago: 60)
      create_mbr_renewal(member: member, ts: (today - 70).to_time)
      expect(listed_ids).not_to include(member.id)
    end

    it 'still lists the member when the only renewal record is far from the expiration' do
      member = expired_member(days_ago: 60)
      create_mbr_renewal(member: member, ts: (today - 400).to_time)
      expect(listed_ids).to include(member.id)
    end

    it 'skips current members' do
      member = create_member(mbr_type: 'full', mbrship_renewal_date: (today - 100).to_time)
      expect(listed_ids).not_to include(member.id)
    end

    it 'skips honorary and lifetime members' do
      honorary = expired_member(mbr_type: 'honorary')
      lifetime = expired_member(mbr_type: 'lifetime')
      expect(listed_ids).not_to include(honorary.id, lifetime.id)
    end

    it 'skips expirations before `since`' do
      member = expired_member(days_ago: 900)
      expect(listed_ids).not_to include(member.id)
      wide = MissedRenewalReport.new(today: today, since: today - 1000)
      expect(wide.rows.map { |r| r.member[:id] }).to include(member.id)
    end

    context 'family units' do
      def family(*members)
        ut_id = DB[:unit_types].where(type: 'family').get(:id) || create_unit_type(type: 'family').id
        unit = create_unit(unit_type: UnitType[ut_id])
        members.each { |m| unit.add_member(Member[m.id]) }
      end

      it "counts a family mate's renewal record for the whole family" do
        payer  = expired_member(mbr_type: 'family')
        spouse = expired_member(mbr_type: 'family')
        family(payer, spouse)
        create_mbr_renewal(member: payer, ts: (today - 65).to_time)
        expect(listed_ids).not_to include(payer.id, spouse.id)
      end

      it 'lists every family member when none has a record, noting who paid' do
        payer  = expired_member(mbr_type: 'family')
        spouse = expired_member(mbr_type: 'family')
        family(payer, spouse)
        dues_payment(payer, on: payer.mbrship_renewal_date.to_date)
        expect(listed_ids).to include(payer.id, spouse.id)
        expect(row_for(spouse).family_mbr_ids).to eq([payer.id])
        expect(row_for(spouse).hints.join).to include("paid by member ##{payer.id}")
      end
    end

    describe 'hints' do
      it 'flags a member with no dues payment' do
        member = expired_member
        expect(row_for(member).hints.join).to include('no dues payment on record')
      end

      it 'flags a renewal date that does not match the latest dues payment' do
        member = expired_member
        dues_payment(member, on: member.mbrship_renewal_date.to_date - 200)
        expect(row_for(member).hints.join).to include('set some other way')
      end

      it 'flags a member the check reported but nobody followed up' do
        member = expired_member(mbrship_renewal_active: true)
        dues_payment(member, on: member.mbrship_renewal_date.to_date)
        expect(row_for(member).hints.join).to include('mbrship_renewal_active = true')
      end

      it 'says "not reached yet" when no check has run since the member came due' do
        action_id = DB[:actions].where(type: 'mbr_renew_check').get(:id)
        DB[:logs].where(action_id: action_id).delete
        create_log(mbr_id: DB[:auth_users].where(id: 22).get(:mbr_id), action_id: action_id,
                   ts: (today - 100).to_time)
        member = expired_member(days_ago: 10)
        expect(row_for(member).hints.join).to include('not reached yet')
      end

      it 'flags a member who paid a little before the anniversary' do
        member = expired_member
        dues_payment(member, on: member.mbrship_renewal_date.to_date - 10)
        expect(row_for(member).hints.join).to include('renewed early')
      end

      it 'flags halted members and members at the contact limit' do
        halted  = expired_member(mbrship_renewal_halt: true)
        maxed   = expired_member(mbrship_renewal_contacts: 2)
        expect(row_for(halted).hints.join).to include('halted')
        expect(row_for(maxed).hints.join).to include('2+ contacts')
      end
    end

    describe '#check_gaps' do
      it 'reports long stretches between renewal checks' do
        action_id = DB[:actions].where(type: 'mbr_renew_check').get(:id)
        admin_id  = DB[:auth_users].where(id: 22).get(:mbr_id)
        create_log(mbr_id: admin_id, action_id: action_id, ts: (today - 200).to_time)
        create_log(mbr_id: admin_id, action_id: action_id, ts: (today - 100).to_time)
        gaps = report.check_gaps
        expect(gaps).to include([today - 200, today - 100, 100])
      end
    end
  end
end
