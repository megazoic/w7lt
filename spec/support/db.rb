require_relative 'factories'

RSpec.configure do |c|
  c.include Factories, :db

  c.around(:example, :db) do |example|
    # auto_savepoint: a DB.transaction opened by app code inside an example becomes a
    # savepoint, so a failure or Sequel::Rollback there undoes only the app's work,
    # just as it would in production, instead of being swallowed by this outer
    # transaction or leaving it aborted.
    DB.transaction(rollback: :always, auto_savepoint: true) { example.run }
  end

  c.before(:suite) do
    # Truncate all tables in leaf-to-root order so FK constraints don't block.
    # RESTART IDENTITY resets serial sequences between runs.
    [
      :member_actions,
      :mbr_renewals,
      :audit_logs,
      :payments,
      :logs,
      :members_events,
      :roles_users,
      :events,
      :units_members,
      :units,
      :members,
      :auth_users,
      :actions,
      :roles,
      :unit_types,
      :event_types,
      :payment_types,
      :payment_methods,
      :refer_types,
      :renewal_event_types,
      :member_action_types
    ].each do |table|
      DB[table].truncate(cascade: true, restart: true) if DB.table_exists?(table)
    end

    # Seed every reference/lookup table the app assumes is populated (roles, action
    # types, renewal event types, payment types/methods, member action types).
    Factories.seed_reference_data

    # The dev/test before-filter in api.rb resolves session[:auth_user_id] dynamically
    # to the lowest-id 'auth_u'-role account (see app/api.rb). Insert exactly one such
    # account, with id 22 to match the a_user_id: 22 default baked into several
    # factories below, so route tests don't blow up on a missing auth_user.
    admin_mbr_id = DB[:members].insert(fname: 'Dev', lname: 'Admin',
                                       email: 'dev_admin@example.com')
    admin_role_id = DB[:roles].where(name: 'auth_u').get(:id)
    DB[:auth_users].insert(id: 22, mbr_id: admin_mbr_id,
                           password: BCrypt::Password.create('Dev@dmin1').to_s,
                           role_id: admin_role_id, new_login: 0,
                           last_login: Time.now, time_pwd_set: Time.now)

    # Seed a renewal-check log so GET /home doesn't crash on nil[:ts].
    renew_check_action_id = DB[:actions].where(type: 'mbr_renew_check').get(:id)
    DB[:logs].insert(mbr_id: admin_mbr_id, a_user_id: 22, ts: Time.now,
                     action_id: renew_check_action_id, notes: 'seed renewal check')
  end
end
