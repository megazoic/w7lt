require 'rack/test'
require 'json'
require_relative '../../../app/api'

# External JSON API — authenticated via secret key in the path, not session cookies.
module MemberTracker
  RSpec.describe 'External API Routes (/api)', :db do
    include Rack::Test::Methods

    def app
      MemberTracker::API.new
    end

    # ── Renewal Find ──────────────────────────────────────────────────────────

    describe 'GET /api/mbr_renewal/find/:secret' do
      it 'returns a rejection payload for an invalid secret' do
        get '/api/mbr_renewal/find/wrong_secret'
        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)).to eq('sorry')
      end

      it 'returns renewal check results for a valid secret' do
        ENV['MBRRENEW_SECRET'] = 'test_renew_secret'
        get '/api/mbr_renewal/find/test_renew_secret'
        expect(last_response.status).to eq(200)
        # seeded mbr_renew_check log has ts=today so RenewalCheck returns :wait
        expect(JSON.parse(last_response.body)).to eq('already checked today')
      ensure
        ENV.delete('MBRRENEW_SECRET')
      end

      it 'lists members coming due since the last check' do
        ENV['MBRRENEW_SECRET'] = 'test_renew_secret'
        check_action = DB[:actions].where(type: 'mbr_renew_check').get(:id)
        DB[:logs].where(action_id: check_action).delete
        create_log(mbr_id: DB[:auth_users].where(id: 22).get(:mbr_id), action_id: check_action,
                   ts: (Date.today - 10).to_time)
        member = create_member(mbr_type: 'full', mbrship_renewal_date: (Date.today + 7).prev_year.to_time)

        get '/api/mbr_renewal/find/test_renew_secret'
        body = JSON.parse(last_response.body)
        expect(body['expiring_from']).to eq((Date.today + 5).to_s)
        expect(body['expiring_through']).to eq((Date.today + 14).to_s)
        entry = body['members'].find { |m| m['mbr_id'] == member.id }
        expect(entry).to include('expires_on' => (Date.today + 7).to_s, 'missing_email' => false,
                                 'family_mbr_ids' => [])
      ensure
        ENV.delete('MBRRENEW_SECRET')
      end
    end

    # ── Renewal 2nd Notice ────────────────────────────────────────────────────

    describe 'GET /api/mbr_renewal/2nd_notice/:secret' do
      it 'returns a rejection payload for an invalid secret' do
        get '/api/mbr_renewal/2nd_notice/wrong_secret'
        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)).to eq('sorry')
      end

      it 'returns members due a second renewal notice for a valid secret' do
        ENV['MBRRENEW_SECRET'] = 'test_renew_secret'
        get '/api/mbr_renewal/2nd_notice/test_renew_secret'
        expect(last_response.status).to eq(200)
        # no active renewals in test DB — get2ndNotice returns ["empty"]
        parsed = JSON.parse(last_response.body)
        expect(parsed).to eq(['empty'])
      ensure
        ENV.delete('MBRRENEW_SECRET')
      end
    end

    # ── Member Sync ───────────────────────────────────────────────────────────

    describe 'GET /api/mbr_sync/SP2ejIsG/:secret' do
      it 'returns a rejection payload for an invalid secret' do
        get '/api/mbr_sync/SP2ejIsG/wrong_secret'
        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)).to eq('sorry')
      end

      it 'returns member sync payload as JSON for a valid secret' do
        ENV['MBRSYNC_SECRET'] = 'test_sync_secret'
        get '/api/mbr_sync/SP2ejIsG/test_sync_secret'
        expect(last_response.status).to eq(200)
        parsed = JSON.parse(last_response.body)
        expect(parsed).to be_a(Hash)
      ensure
        ENV.delete('MBRSYNC_SECRET')
      end
    end
  end
end
