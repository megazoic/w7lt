require_relative '../../../app/api'

module MemberTracker
  RSpec.describe PaymentService, :db do
    let(:dues_type_id)     { DB[:payment_types].where(type: 'Dues').get(:id) }
    let(:donation_type_id) { DB[:payment_types].where(type: 'Donation Other').get(:id) }
    let(:cash_method_id)   { DB[:payment_methods].where(mode: 'Cash').get(:id) }
    let(:auth_uid)         { 22 }

    def donation_params(member, overrides = {})
      { "mbr_id" => member.id.to_s, "payment_type" => donation_type_id.to_s,
        "payment_method" => cash_method_id.to_s, "nonDues_pmt" => "25", "notes" => ""
      }.merge(overrides)
    end

    def dues_params(member, overrides = {})
      { "mbr_id" => member.id.to_s, "payment_type" => dues_type_id.to_s,
        "payment_method" => cash_method_id.to_s, "mbr_type" => "full",
        "mbr_type_old" => "none", "notes" => ""
      }.merge(overrides)
    end

    describe '.call' do
      context 'donation payment' do
        it 'returns an ok result pointing to the payments page' do
          member = create_member
          result = PaymentService.call(donation_params(member), auth_uid)
          expect(result.ok?).to be true
          expect(result.redirect_path).to eq('/m/payments/show')
        end

        it 'creates exactly one payment record and one donation log record' do
          member = create_member
          donation_action_id = DB[:actions].where(type: 'donation').get(:id)
          PaymentService.call(donation_params(member), auth_uid)
          expect(DB[:payments].where(mbr_id: member.id).count).to eq(1)
          expect(DB[:logs].where(mbr_id: member.id, action_id: donation_action_id).count).to eq(1)
        end

        it 'links the payment to its log' do
          member = create_member
          PaymentService.call(donation_params(member), auth_uid)
          pay = DB[:payments].where(mbr_id: member.id).first
          log = DB[:logs].where(id: pay[:log_id]).first
          expect(log).not_to be_nil
          expect(log[:mbr_id]).to eq(member.id)
        end

        it 'returns an error result when the amount is blank (DB constraint)' do
          member = create_member
          result = PaymentService.call(donation_params(member, "nonDues_pmt" => ""), auth_uid)
          expect(result.ok?).to be false
          expect(result.redirect_path).to eq('/m/payments/show')
        end
      end

      context 'dues payment — new member (no prior renewal date)' do
        it 'returns an ok result' do
          member = create_member
          result = PaymentService.call(dues_params(member), auth_uid)
          expect(result.ok?).to be true
        end

        it 'sets mbr_type and mbrship_renewal_date on the member' do
          member = create_member
          PaymentService.call(dues_params(member), auth_uid)
          updated = Member[member.id]
          expect(updated.mbr_type).to eq('full')
          expect(updated.mbrship_renewal_date).not_to be_nil
        end

        it 'writes an audit log entry for the mbr_type change' do
          member = create_member
          PaymentService.call(dues_params(member), auth_uid)
          expect(DB[:audit_logs].where(mbr_id: member.id, column: 'mbr_type').count).to eq(1)
        end
      end

      context 'dues payment — returning member (existing renewal date)' do
        it 'advances the renewal date and returns an ok result' do
          old_date = DateTime.now - 400
          member = create_member(mbr_type: 'full', mbrship_renewal_date: old_date)
          result = PaymentService.call(dues_params(member, "mbr_type_old" => "full"), auth_uid)
          expect(result.ok?).to be true
          new_date = Member[member.id].mbrship_renewal_date
          expect(new_date.to_time).to be > old_date.to_time
        end
      end

      context 'family dues payment — no family unit exists' do
        it 'returns an error result without creating a payment record' do
          member = create_member
          params = dues_params(member, "mbr_type" => "family", "mbr_type_old" => "none")
          result = PaymentService.call(params, auth_uid)
          expect(result.ok?).to be false
          expect(result.redirect_path).to eq('/m/unit/create')
          expect(result.message).to include('family unit')
          expect(DB[:payments].where(mbr_id: member.id).count).to eq(0)
        end
      end

      context 'missing payment type or method' do
        let(:old_date) { DateTime.now - 400 }

        it 'rejects a dues payment with no payment method without touching the member' do
          member = create_member(mbr_type: 'full', mbrship_renewal_date: old_date)
          before = Member[member.id].values.slice(:mbr_type, :mbrship_renewal_date)
          params = dues_params(member, "mbr_type_old" => "full", "payment_method" => "")
          result = PaymentService.call(params, auth_uid)
          expect(result.ok?).to be false
          expect(result.redirect_path).to eq("/m/payment/new/#{member.id}")
          expect(result.message).to include('payment method')
          expect(DB[:payments].where(mbr_id: member.id).count).to eq(0)
          expect(Member[member.id].values.slice(:mbr_type, :mbrship_renewal_date)).to eq(before)
        end

        it 'rejects a payment with no payment type' do
          member = create_member
          result = PaymentService.call(dues_params(member, "payment_type" => ""), auth_uid)
          expect(result.ok?).to be false
          expect(DB[:payments].where(mbr_id: member.id).count).to eq(0)
        end

        it 'rejects a payment method id that does not exist' do
          member = create_member
          result = PaymentService.call(donation_params(member, "payment_method" => "999999"), auth_uid)
          expect(result.ok?).to be false
          expect(DB[:payments].where(mbr_id: member.id).count).to eq(0)
        end
      end

      context 'family dues payment — returning family' do
        let(:old_date) { DateTime.now - 400 }

        def family_of_three
          ut_id = DB[:unit_types].where(type: 'family').get(:id) || create_unit_type(type: 'family').id
          unit = create_unit(unit_type: UnitType[ut_id])
          payer, spouse, child = 3.times.map do
            create_member(mbr_type: 'family', mbrship_renewal_date: old_date)
          end
          [payer, spouse, child].each { |m| unit.add_member(Member[m.id]) }
          [payer, spouse, child]
        end

        def family_dues_params(payer)
          dues_params(payer, "mbr_type" => "family", "mbr_type_old" => "family")
        end

        it 'gives every family member the same new renewal date' do
          payer, spouse, child = family_of_three
          result = PaymentService.call(family_dues_params(payer), auth_uid)
          expect(result.ok?).to be true
          dates = [payer, spouse, child].map { |m| Member[m.id].mbrship_renewal_date }
          expect(dates.uniq.size).to eq(1)
          expect(dates.first.to_time).to be > old_date.to_time
        end

        # Regression: production incident 2026-12-07. The payer's renewal date was
        # written before the transaction, so when the payment insert failed the payer
        # stayed "Current" with no payment and the rest of the family stayed expired.
        it 'leaves every member untouched when saving the payment fails' do
          payer, spouse, child = family_of_three
          ids = [payer, spouse, child].map(&:id)
          before = ids.map { |id| Member[id].values.slice(:mbr_type, :mbrship_renewal_date,
                                                          :mbrship_renewal_active, :mbrship_renewal_contacts) }
          allow_any_instance_of(Payment).to receive(:save).and_raise(Sequel::DatabaseError, 'simulated failure')

          result = PaymentService.call(family_dues_params(payer), auth_uid)

          expect(result.ok?).to be false
          after = ids.map { |id| Member[id].values.slice(:mbr_type, :mbrship_renewal_date,
                                                         :mbrship_renewal_active, :mbrship_renewal_contacts) }
          expect(after).to eq(before)
          expect(DB[:audit_logs].where(mbr_id: ids).count).to eq(0)
          expect(DB[:payments].where(mbr_id: ids).count).to eq(0)
        end
      end

      context 'upgrade to lifetime from a family unit' do
        let(:current_date) { DateTime.now - 330 } # renewed 330 days ago: still current
        let(:expired_date) { DateTime.now - 400 }

        def family_unit(*members)
          ut_id = DB[:unit_types].where(type: 'family').get(:id) || create_unit_type(type: 'family').id
          unit = create_unit(unit_type: UnitType[ut_id], name: 'Test family')
          members.each { |m| unit.add_member(Member[m.id]) }
          unit
        end

        def family_members(n, renewal_date)
          n.times.map { create_member(mbr_type: 'family', mbrship_renewal_date: renewal_date) }
        end

        def pay_as(member, type)
          PaymentService.call(dues_params(member, "mbr_type" => type, "mbr_type_old" => "family"), auth_uid)
        end

        it 'goes through for a current family of 2, making both members lifetime' do
          payer, spouse = family_members(2, current_date)
          unit = family_unit(payer, spouse)
          result = pay_as(payer, 'lifetime')
          expect(result.ok?).to be true
          [payer, spouse].each do |m|
            expect(Member[m.id].mbr_type).to eq('lifetime')
            expect(Member[m.id].mbrship_renewal_date.year).to eq(2100)
          end
          expect(Unit[unit.id].active).to eq(0)
          expect(Unit[unit.id].members.map(&:id)).to eq([spouse.id])
        end

        it 'audits the spouse changes against the payment so they can be rolled back' do
          payer, spouse = family_members(2, current_date)
          family_unit(payer, spouse)
          pay_as(payer, 'lifetime')
          pay_id = DB[:payments].where(mbr_id: payer.id).get(:id)
          expect(DB[:audit_logs].where(mbr_id: spouse.id, pay_id: pay_id).select_map(:column))
            .to match_array(%w[mbr_type mbrship_renewal_date])
        end

        it 'makes every member lifetime for a current family of 3' do
          members = family_members(3, current_date)
          family_unit(*members)
          expect(pay_as(members.first, 'lifetime').ok?).to be true
          expect(members.map { |m| Member[m.id].mbr_type }.uniq).to eq(['lifetime'])
        end

        it 'still refuses a second dues payment from a current family of 2' do
          payer, spouse = family_members(2, current_date)
          family_unit(payer, spouse)
          result = pay_as(payer, 'full')
          expect(result.ok?).to be false
          expect(result.message).to include('already paid')
          expect(Member[payer.id].mbr_type).to eq('family')
        end

        it 'works as before for an expired family of 2' do
          payer, spouse = family_members(2, expired_date)
          family_unit(payer, spouse)
          expect(pay_as(payer, 'lifetime').ok?).to be true
          expect(Member[spouse.id].mbr_type).to eq('lifetime')
        end
      end

      context 'non-renewal followup auto-completion on dues payment' do
        it 'marks an open non_renew_followup action as completed' do
          member = create_member
          action = create_member_action(member: member)
          expect(action.completed).to be false

          PaymentService.call(dues_params(member), auth_uid)

          expect(DB[:member_actions].where(id: action.id).get(:completed)).to be true
        end

        it 'creates a log entry linked to the closed action' do
          member = create_member
          action = create_member_action(member: member)
          PaymentService.call(dues_params(member), auth_uid)
          log = DB[:logs].where(mbr_action_id: action.id).first
          expect(log).not_to be_nil
          expect(log[:notes]).to include('dues payment')
        end

        it 'closes multiple open followup actions for the same member' do
          member  = create_member
          action1 = create_member_action(member: member)
          action2 = create_member_action(member: member)
          PaymentService.call(dues_params(member), auth_uid)
          expect(DB[:member_actions].where(id: action1.id).get(:completed)).to be true
          expect(DB[:member_actions].where(id: action2.id).get(:completed)).to be true
        end

        it 'does not affect followup actions belonging to a different member' do
          payer   = create_member
          other   = create_member
          action  = create_member_action(member: other)
          PaymentService.call(dues_params(payer), auth_uid)
          expect(DB[:member_actions].where(id: action.id).get(:completed)).to be false
        end

        it 'does not close followup actions when the payment is a donation' do
          member = create_member
          action = create_member_action(member: member)
          PaymentService.call(donation_params(member), auth_uid)
          expect(DB[:member_actions].where(id: action.id).get(:completed)).to be false
        end
      end

      context 'callme note in jotform submission' do
        it 'creates a member_action when notes contain "leader? Yes"' do
          member = create_member
          params = donation_params(member, "notes" => "form data\nAre you a club leader? Yes, please call")
          PaymentService.call(params, auth_uid)
          expect(DB[:member_actions].where(member_target: member.id).count).to eq(1)
        end

        it 'does not create a member_action when notes lack the leader callback trigger' do
          member = create_member
          PaymentService.call(donation_params(member), auth_uid)
          expect(DB[:member_actions].where(member_target: member.id).count).to eq(0)
        end
      end
    end
  end
end
