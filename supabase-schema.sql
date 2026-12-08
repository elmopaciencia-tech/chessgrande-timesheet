-- Supabase schema for Chess payroll app
-- Safe to paste into the Supabase SQL editor.
-- This script creates:
--   1) profiles
--   2) payroll_submissions
--   3) payroll_entries
--   4) draft_timesheet_entries
--   5) quick_add_templates
--   6) employee_notices / employee_notice_recipients
-- plus Row Level Security (RLS) policies.

begin;

-- -------------------------------------------------------------------
-- 0) Helpers
-- -------------------------------------------------------------------
-- gen_random_uuid() is used for primary keys.
create extension if not exists pgcrypto;

create or replace function public.set_updated_at()
returns trigger
language plpgsql
set search_path = pg_catalog, public
as $$
begin
  new.updated_at = now();
  return new;
end;
$$;

revoke all on function public.set_updated_at() from public;
revoke all on function public.set_updated_at() from anon;
revoke all on function public.set_updated_at() from authenticated;
grant execute on function public.set_updated_at() to service_role;

-- -------------------------------------------------------------------
-- 1) Profiles table
-- -------------------------------------------------------------------
-- Stores app-level user metadata and role.
-- id mirrors auth.users.id.
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  full_name text not null default '',
  username text,
  phone_number text,
  bank_account_number text,
  bank_name text,
  account_type text,
  hourly_rate numeric(10,2) not null default 0 check (hourly_rate >= 0),
  pay_policy text not null default 'monthly_hourly' check (pay_policy in ('monthly_hourly', 'weekly_stipend')),
  weekly_stipend_amount numeric(10,2) not null default 0 check (weekly_stipend_amount >= 0),
  promotion_hours_target numeric(10,2) not null default 0 check (promotion_hours_target >= 0),
  avatar_r2_key text,
  role text not null default 'employee' check (role in ('employee', 'manager', 'webadmin')),
  seniority_level text default 'chess_coach' check (
    seniority_level is null
    or seniority_level in ('trainee', 'chess_coach', 'senior_chess_coach')
  ),
  created_at timestamptz not null default now()
);

comment on table public.profiles is 'Application profile and role for each authenticated user.';
comment on column public.profiles.role is 'Allowed values: employee, manager, webadmin.';
comment on column public.profiles.username is 'Optional profile username.';
comment on column public.profiles.phone_number is 'Optional profile phone number.';
comment on column public.profiles.bank_account_number is 'Optional bank account number used for payroll.';
comment on column public.profiles.bank_name is 'Optional bank name for payroll.';
comment on column public.profiles.account_type is 'Optional account type (e.g. savings/current).';
comment on column public.profiles.hourly_rate is 'Default payroll rate per hour.';
comment on column public.profiles.pay_policy is 'Manager-controlled compensation policy: monthly_hourly or weekly_stipend.';
comment on column public.profiles.weekly_stipend_amount is 'Manager-controlled fixed stipend for each qualifying trainee week.';
comment on column public.profiles.promotion_hours_target is 'Manager-controlled confirmed-hours target for trainee promotion review.';

-- For existing projects, safely add profile customization columns if missing.
alter table public.profiles add column if not exists username text;
alter table public.profiles add column if not exists phone_number text;
alter table public.profiles add column if not exists bank_account_number text;
alter table public.profiles add column if not exists bank_name text;
alter table public.profiles add column if not exists account_type text;
alter table public.profiles add column if not exists hourly_rate numeric(10,2);
alter table public.profiles add column if not exists pay_policy text;
alter table public.profiles add column if not exists weekly_stipend_amount numeric(10,2);
alter table public.profiles add column if not exists promotion_hours_target numeric(10,2);
alter table public.profiles add column if not exists avatar_r2_key text;
alter table public.profiles add column if not exists seniority_level text;
comment on column public.profiles.seniority_level is 'Coaching role: trainee, chess_coach, or senior_chess_coach.';

-- Every profile can carry a coaching role, regardless of its application access role.
update public.profiles
set seniority_level = 'chess_coach'
where seniority_level is null;

update public.profiles
set hourly_rate = 0
where hourly_rate is null;

update public.profiles
set pay_policy = case
  when seniority_level = 'trainee' then 'weekly_stipend'
  else 'monthly_hourly'
end;

update public.profiles
set weekly_stipend_amount = 0
where weekly_stipend_amount is null;

update public.profiles
set promotion_hours_target = 0
where promotion_hours_target is null;

alter table public.profiles alter column seniority_level set default 'chess_coach';
alter table public.profiles alter column hourly_rate set default 0;
alter table public.profiles alter column hourly_rate set not null;
alter table public.profiles alter column pay_policy set default 'monthly_hourly';
alter table public.profiles alter column pay_policy set not null;
alter table public.profiles alter column weekly_stipend_amount set default 0;
alter table public.profiles alter column weekly_stipend_amount set not null;
alter table public.profiles alter column promotion_hours_target set default 0;
alter table public.profiles alter column promotion_hours_target set not null;
alter table public.profiles drop constraint if exists profiles_seniority_level_check;
alter table public.profiles
add constraint profiles_seniority_level_check
check (
  seniority_level is null
  or seniority_level in ('trainee', 'chess_coach', 'senior_chess_coach')
);
alter table public.profiles drop constraint if exists profiles_hourly_rate_check;
alter table public.profiles
add constraint profiles_hourly_rate_check check (hourly_rate >= 0);
alter table public.profiles drop constraint if exists profiles_pay_policy_check;
alter table public.profiles
add constraint profiles_pay_policy_check
check (pay_policy in ('monthly_hourly', 'weekly_stipend'));
alter table public.profiles drop constraint if exists profiles_pay_policy_seniority_check;
alter table public.profiles
add constraint profiles_pay_policy_seniority_check
check (
  (seniority_level = 'trainee' and pay_policy = 'weekly_stipend')
  or (seniority_level is distinct from 'trainee' and pay_policy = 'monthly_hourly')
);
alter table public.profiles drop constraint if exists profiles_weekly_stipend_amount_check;
alter table public.profiles
add constraint profiles_weekly_stipend_amount_check check (weekly_stipend_amount >= 0);
alter table public.profiles drop constraint if exists profiles_promotion_hours_target_check;
alter table public.profiles
add constraint profiles_promotion_hours_target_check check (promotion_hours_target >= 0);

create or replace function public.enforce_profile_seniority()
returns trigger
language plpgsql
set search_path = pg_catalog, public
as $$
begin
  if new.seniority_level is null then
    new.seniority_level := 'chess_coach';
  end if;
  return new;
end;
$$;

revoke all on function public.enforce_profile_seniority() from public;
revoke all on function public.enforce_profile_seniority() from anon;
revoke all on function public.enforce_profile_seniority() from authenticated;

drop trigger if exists profiles_enforce_seniority on public.profiles;
create trigger profiles_enforce_seniority
before insert or update of role, seniority_level on public.profiles
for each row execute function public.enforce_profile_seniority();

-- Keep ordinary profile fields editable through the existing RLS policies, but
-- reserve seniority_level changes for the restricted RPC below.
revoke update on public.profiles from authenticated;
grant update (
  id,
  full_name,
  username,
  phone_number,
  bank_account_number,
  bank_name,
  account_type,
  hourly_rate,
  avatar_r2_key
) on public.profiles to authenticated;

create schema if not exists authz;
revoke all on schema authz from public;
revoke all on schema authz from anon;
grant usage on schema authz to authenticated;
grant usage on schema authz to service_role;

create or replace function authz.current_profile_role()
returns text
language sql
stable
security definer
set search_path = pg_catalog, public
as $$
  select p.role
  from public.profiles as p
  where p.id = auth.uid()
$$;

create or replace function authz.has_app_role(required_roles text[])
returns boolean
language sql
stable
security definer
set search_path = pg_catalog, public
as $$
  select coalesce(authz.current_profile_role() = any(required_roles), false)
$$;

revoke all on function authz.current_profile_role() from public;
revoke all on function authz.current_profile_role() from anon;
revoke all on function authz.has_app_role(text[]) from public;
revoke all on function authz.has_app_role(text[]) from anon;
grant execute on function authz.current_profile_role() to authenticated;
grant execute on function authz.current_profile_role() to service_role;
grant execute on function authz.has_app_role(text[]) to authenticated;
grant execute on function authz.has_app_role(text[]) to service_role;

-- Application roles are privileged. Keep them out of ordinary profile updates
-- and expose only this webadmin-gated transition.
drop function if exists public.set_profile_app_role(uuid, text);
create or replace function public.set_profile_app_role(
  target_profile_id uuid,
  new_role text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  current_target_role text;
begin
  if not authz.has_app_role(array['webadmin']) then
    raise exception 'Only webadmins can change application roles.'
      using errcode = '42501';
  end if;

  if new_role is null or new_role not in ('employee', 'manager', 'webadmin') then
    raise exception 'Application role must be employee, manager, or webadmin.'
      using errcode = '22023';
  end if;

  lock table public.profiles in share row exclusive mode;

  select role
  into current_target_role
  from public.profiles
  where id = target_profile_id
  for update;

  if not found then
    raise exception 'Profile was not found.'
      using errcode = 'P0002';
  end if;

  if current_target_role = 'webadmin'
    and new_role <> 'webadmin'
    and (select count(*) from public.profiles where role = 'webadmin') <= 1 then
    raise exception 'The last webadmin cannot be demoted.'
      using errcode = '22023';
  end if;

  update public.profiles
  set role = new_role
  where id = target_profile_id;

  return jsonb_build_object(
    'id', target_profile_id,
    'role', new_role
  );
end;
$$;

revoke all on function public.set_profile_app_role(uuid, text) from public;
revoke all on function public.set_profile_app_role(uuid, text) from anon;
revoke all on function public.set_profile_app_role(uuid, text) from authenticated;
grant execute on function public.set_profile_app_role(uuid, text) to authenticated;

-- Managers and webadmins can change payroll role and compensation policy for any profile.
-- Keeping this as a narrow security-definer RPC avoids granting broad profile updates.
drop function if exists public.set_employee_seniority(uuid, text);
drop function if exists public.set_profile_payroll_settings(uuid, text, numeric);
drop function if exists public.set_profile_payroll_settings(uuid, text, numeric, text, numeric, numeric);
create or replace function public.set_profile_payroll_settings(
  target_profile_id uuid,
  new_seniority_level text,
  new_hourly_rate numeric,
  new_pay_policy text,
  new_weekly_stipend_amount numeric,
  new_promotion_hours_target numeric
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  updated_seniority text;
  updated_hourly_rate numeric;
  locked_pay_policy text;
  updated_pay_policy text;
  updated_weekly_stipend_amount numeric;
  updated_promotion_hours_target numeric;
begin
  if not authz.has_app_role(array['manager', 'webadmin']) then
    raise exception 'Only managers and webadmins can change payroll profile settings.'
      using errcode = '42501';
  end if;

  if new_seniority_level is null
    or new_seniority_level not in ('trainee', 'chess_coach', 'senior_chess_coach') then
    raise exception 'Invalid coaching role.'
      using errcode = '22023';
  end if;

  if new_hourly_rate is null or new_hourly_rate < 0 then
    raise exception 'Hourly rate must be zero or greater.'
      using errcode = '22023';
  end if;

  locked_pay_policy := case
    when new_seniority_level = 'trainee' then 'weekly_stipend'
    else 'monthly_hourly'
  end;

  if new_pay_policy is distinct from locked_pay_policy then
    raise exception 'Pay structure is locked by role: trainees use weekly stipend; coaches use monthly hourly.'
      using errcode = '22023';
  end if;

  if new_weekly_stipend_amount is null or new_weekly_stipend_amount < 0 then
    raise exception 'Weekly stipend must be zero or greater.'
      using errcode = '22023';
  end if;

  if new_promotion_hours_target is null or new_promotion_hours_target < 0 then
    raise exception 'Promotion target must be zero or greater.'
      using errcode = '22023';
  end if;

  update public.profiles
  set seniority_level = new_seniority_level,
      hourly_rate = new_hourly_rate,
      pay_policy = locked_pay_policy,
      weekly_stipend_amount = new_weekly_stipend_amount,
      promotion_hours_target = new_promotion_hours_target
  where id = target_profile_id
  returning
    seniority_level,
    hourly_rate,
    pay_policy,
    weekly_stipend_amount,
    promotion_hours_target
  into
    updated_seniority,
    updated_hourly_rate,
    updated_pay_policy,
    updated_weekly_stipend_amount,
    updated_promotion_hours_target;

  if updated_seniority is null then
    raise exception 'Profile was not found.'
      using errcode = 'P0002';
  end if;

  return jsonb_build_object(
    'seniority_level', updated_seniority,
    'hourly_rate', updated_hourly_rate,
    'pay_policy', updated_pay_policy,
    'weekly_stipend_amount', updated_weekly_stipend_amount,
    'promotion_hours_target', updated_promotion_hours_target
  );
end;
$$;

revoke all on function public.set_profile_payroll_settings(uuid, text, numeric, text, numeric, numeric) from public;
revoke all on function public.set_profile_payroll_settings(uuid, text, numeric, text, numeric, numeric) from anon;
revoke all on function public.set_profile_payroll_settings(uuid, text, numeric, text, numeric, numeric) from authenticated;
grant execute on function public.set_profile_payroll_settings(uuid, text, numeric, text, numeric, numeric) to authenticated;

-- -------------------------------------------------------------------
-- 2) Payroll submissions table
-- -------------------------------------------------------------------
-- One row per employee per submitted monthly or weekly payroll snapshot.
create table if not exists public.payroll_submissions (
  id uuid primary key default gen_random_uuid(),
  employee_id uuid not null references public.profiles(id) on delete cascade,
  employee_name text not null,
  bank_name text,
  account_type text,
  bank_account text not null,
  month text not null,           -- format: YYYY-MM
  month_label text not null,     -- e.g. "May 2026"
  period_type text not null default 'monthly' check (period_type in ('monthly', 'weekly')),
  period_start date,
  period_end date,
  pay_policy text not null default 'monthly_hourly' check (pay_policy in ('monthly_hourly', 'weekly_stipend')),
  hourly_rate numeric(10,2) not null check (hourly_rate >= 0),
  weekly_stipend_amount numeric(10,2) not null default 0 check (weekly_stipend_amount >= 0),
  promotion_hours_target numeric(10,2) not null default 0 check (promotion_hours_target >= 0),
  total_hours numeric(10,2) not null check (total_hours >= 0),
  base_pay numeric(12,2) not null default 0 check (base_pay >= 0),
  reimbursement_pay numeric(12,2) not null default 0 check (reimbursement_pay >= 0),
  total_pay numeric(12,2) not null check (total_pay >= 0),
  submitted_at timestamptz not null default now(),
  paid_at timestamptz,
  paid_by uuid references public.profiles(id) on delete set null
);

comment on table public.payroll_submissions is 'Submitted monthly or weekly payroll snapshots by employees.';

create index if not exists payroll_submissions_employee_id_idx
  on public.payroll_submissions (employee_id);
create index if not exists payroll_submissions_month_idx
  on public.payroll_submissions (month);
create index if not exists payroll_submissions_submitted_at_idx
  on public.payroll_submissions (submitted_at desc);
create index if not exists payroll_submissions_paid_at_idx
  on public.payroll_submissions (paid_at);

-- For existing projects, safely add newly-added submission fields if missing.
alter table public.payroll_submissions add column if not exists bank_name text;
alter table public.payroll_submissions add column if not exists account_type text;
alter table public.payroll_submissions add column if not exists period_type text;
alter table public.payroll_submissions add column if not exists period_start date;
alter table public.payroll_submissions add column if not exists period_end date;
alter table public.payroll_submissions add column if not exists pay_policy text;
alter table public.payroll_submissions add column if not exists weekly_stipend_amount numeric(10,2);
alter table public.payroll_submissions add column if not exists promotion_hours_target numeric(10,2);
alter table public.payroll_submissions add column if not exists base_pay numeric(12,2);
alter table public.payroll_submissions add column if not exists reimbursement_pay numeric(12,2);
alter table public.payroll_submissions add column if not exists paid_at timestamptz;
alter table public.payroll_submissions add column if not exists paid_by uuid references public.profiles(id) on delete set null;

update public.payroll_submissions
set period_type = coalesce(period_type, 'monthly'),
    pay_policy = coalesce(pay_policy, 'monthly_hourly'),
    weekly_stipend_amount = coalesce(weekly_stipend_amount, 0),
    promotion_hours_target = coalesce(promotion_hours_target, 0),
    base_pay = coalesce(base_pay, total_pay),
    reimbursement_pay = coalesce(reimbursement_pay, 0);

alter table public.payroll_submissions alter column period_type set default 'monthly';
alter table public.payroll_submissions alter column period_type set not null;
alter table public.payroll_submissions alter column pay_policy set default 'monthly_hourly';
alter table public.payroll_submissions alter column pay_policy set not null;
alter table public.payroll_submissions alter column weekly_stipend_amount set default 0;
alter table public.payroll_submissions alter column weekly_stipend_amount set not null;
alter table public.payroll_submissions alter column promotion_hours_target set default 0;
alter table public.payroll_submissions alter column promotion_hours_target set not null;
alter table public.payroll_submissions alter column base_pay set default 0;
alter table public.payroll_submissions alter column base_pay set not null;
alter table public.payroll_submissions alter column reimbursement_pay set default 0;
alter table public.payroll_submissions alter column reimbursement_pay set not null;
alter table public.payroll_submissions drop constraint if exists payroll_submissions_period_type_check;
alter table public.payroll_submissions
add constraint payroll_submissions_period_type_check check (period_type in ('monthly', 'weekly'));
alter table public.payroll_submissions drop constraint if exists payroll_submissions_pay_policy_check;
alter table public.payroll_submissions
add constraint payroll_submissions_pay_policy_check check (pay_policy in ('monthly_hourly', 'weekly_stipend'));
alter table public.payroll_submissions drop constraint if exists payroll_submissions_weekly_stipend_amount_check;
alter table public.payroll_submissions
add constraint payroll_submissions_weekly_stipend_amount_check check (weekly_stipend_amount >= 0);
alter table public.payroll_submissions drop constraint if exists payroll_submissions_promotion_hours_target_check;
alter table public.payroll_submissions
add constraint payroll_submissions_promotion_hours_target_check check (promotion_hours_target >= 0);
alter table public.payroll_submissions drop constraint if exists payroll_submissions_base_pay_check;
alter table public.payroll_submissions
add constraint payroll_submissions_base_pay_check check (base_pay >= 0);
alter table public.payroll_submissions drop constraint if exists payroll_submissions_reimbursement_pay_check;
alter table public.payroll_submissions
add constraint payroll_submissions_reimbursement_pay_check check (reimbursement_pay >= 0);
alter table public.payroll_submissions drop constraint if exists payroll_submissions_period_dates_check;
alter table public.payroll_submissions
add constraint payroll_submissions_period_dates_check
check (
  (period_type = 'monthly' and (period_start is null or period_end is null or period_start <= period_end))
  or (period_type = 'weekly' and period_start is not null and period_end = period_start + 6)
);

create unique index if not exists payroll_submissions_employee_weekly_stipend_unique_idx
  on public.payroll_submissions (employee_id, period_start)
  where period_type = 'weekly' and pay_policy = 'weekly_stipend';

revoke update on public.payroll_submissions from anon, authenticated;
grant update (paid_at, paid_by) on public.payroll_submissions to authenticated;
grant update (total_hours, base_pay, reimbursement_pay, total_pay) on public.payroll_submissions to authenticated;

-- Price unpaid trainee submissions that were created before a manager configured
-- the stipend. Existing nonzero snapshots and paid submissions remain immutable.
create or replace function public.backfill_unpriced_trainee_submissions()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  update public.payroll_submissions as submission
  set
    weekly_stipend_amount = case
      when submission.weekly_stipend_amount = 0
        and new.weekly_stipend_amount > 0
      then new.weekly_stipend_amount
      else submission.weekly_stipend_amount
    end,
    promotion_hours_target = case
      when submission.promotion_hours_target = 0
        and new.promotion_hours_target > 0
      then new.promotion_hours_target
      else submission.promotion_hours_target
    end,
    base_pay = case
      when submission.weekly_stipend_amount = 0
        and new.weekly_stipend_amount > 0
        and submission.total_hours > 0
      then new.weekly_stipend_amount
      else submission.base_pay
    end,
    total_pay = case
      when submission.weekly_stipend_amount = 0
        and new.weekly_stipend_amount > 0
        and submission.total_hours > 0
      then new.weekly_stipend_amount + submission.reimbursement_pay
      else submission.total_pay
    end
  where submission.employee_id = new.id
    and submission.period_type = 'weekly'
    and submission.pay_policy = 'weekly_stipend'
    and submission.paid_at is null
    and (
      (
        submission.weekly_stipend_amount = 0
        and new.weekly_stipend_amount > 0
      )
      or (
        submission.promotion_hours_target = 0
        and new.promotion_hours_target > 0
      )
    );

  return new;
end;
$$;

revoke all on function public.backfill_unpriced_trainee_submissions() from public;
revoke all on function public.backfill_unpriced_trainee_submissions() from anon;
revoke all on function public.backfill_unpriced_trainee_submissions() from authenticated;

drop trigger if exists profiles_backfill_unpriced_trainee_submissions on public.profiles;
create trigger profiles_backfill_unpriced_trainee_submissions
after update of weekly_stipend_amount, promotion_hours_target on public.profiles
for each row
when (
  old.weekly_stipend_amount is distinct from new.weekly_stipend_amount
  or old.promotion_hours_target is distinct from new.promotion_hours_target
)
execute function public.backfill_unpriced_trainee_submissions();

-- -------------------------------------------------------------------
-- 3) Payroll entries table
-- -------------------------------------------------------------------
-- Detailed line items linked to a submission snapshot.
create table if not exists public.payroll_entries (
  id uuid primary key default gen_random_uuid(),
  submission_id uuid not null references public.payroll_submissions(id) on delete cascade,
  school_name text not null,
  date date not null,
  type text not null,
  start_time time,
  end_time time,
  hours numeric(10,2) not null default 0 check (hours >= 0),
  replacement_name text,
  custom_rate numeric(10,2) check (custom_rate is null or custom_rate >= 0),
  claim_notes text,
  claim_image_url text,
  calendar_color text
);

comment on table public.payroll_entries is 'Per-entry details for each submitted payroll.';
comment on column public.payroll_entries.claim_image_url is 'Optional URL in Supabase Storage for claim proof image.';

create index if not exists payroll_entries_submission_id_idx
  on public.payroll_entries (submission_id);
create index if not exists payroll_entries_date_idx
  on public.payroll_entries (date);

alter table public.payroll_entries add column if not exists calendar_color text;
alter table public.payroll_entries drop constraint if exists payroll_entries_calendar_color_check;
alter table public.payroll_entries
add constraint payroll_entries_calendar_color_check
check (
  calendar_color is null
  or calendar_color in (
    '#FFF689', '#F4D35E', '#FFB88A', '#FF9C5B', '#F67B45', '#FBC2C2',
    '#E39B99', '#CB7876', '#B4CFA4', '#8BA47C', '#62866C', '#A0C5E3',
    '#81B2D9', '#32769B', '#BBA6DD', '#8C7DA8', '#64557B', '#1E2136'
  )
);

grant update (
  school_name,
  date,
  type,
  start_time,
  end_time,
  hours,
  replacement_name,
  custom_rate,
  claim_notes,
  claim_image_url,
  calendar_color
) on public.payroll_entries to authenticated;

-- -------------------------------------------------------------------
-- 4) Draft timesheet entries table
-- -------------------------------------------------------------------
-- Editable working rows. Submitted payroll copies these rows into
-- payroll_submissions/payroll_entries and then locks the source drafts.
create table if not exists public.draft_timesheet_entries (
  id uuid primary key default gen_random_uuid(),
  employee_id uuid not null references public.profiles(id) on delete cascade,
  created_by uuid references public.profiles(id),
  updated_by uuid references public.profiles(id),
  submission_id uuid references public.payroll_submissions(id) on delete set null,
  status text not null default 'active' check (status in ('active', 'submitted')),
  school_name text not null default '',
  date date not null,
  type text not null check (type in ('School Coaching', 'Replacement', 'Claim', 'Camp', 'Private', 'Event', 'schoolCoaching', 'replacement', 'claim')),
  start_time text,
  end_time text,
  start_time_minutes integer not null default 0,
  hours numeric(10,2) not null default 0 check (hours >= 0),
  replacement_name text,
  custom_rate numeric(10,2) check (custom_rate is null or custom_rate >= 0),
  notes text,
  repeats_weekly boolean not null default false,
  repeat_until date,
  claim_notes text,
  claim_cost numeric(10,2) check (claim_cost is null or claim_cost >= 0),
  claim_amount_cents integer not null default 0 check (claim_amount_cents >= 0),
  claim_proof_name text,
  claim_image_path text,
  claim_proof_data_url text,
  claim_image_url text,
  calendar_color text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

comment on table public.draft_timesheet_entries is 'Editable cross-device payroll draft entries before monthly submission.';
comment on column public.draft_timesheet_entries.status is 'active rows can be edited; submitted rows are locked source drafts linked to a payroll snapshot.';

alter table public.draft_timesheet_entries add column if not exists start_time text;
alter table public.draft_timesheet_entries add column if not exists end_time text;
alter table public.draft_timesheet_entries add column if not exists start_time_minutes integer not null default 0;
alter table public.draft_timesheet_entries add column if not exists custom_rate numeric(10,2) check (custom_rate is null or custom_rate >= 0);
alter table public.draft_timesheet_entries add column if not exists notes text;
alter table public.draft_timesheet_entries add column if not exists repeats_weekly boolean not null default false;
alter table public.draft_timesheet_entries add column if not exists repeat_until date;
alter table public.draft_timesheet_entries add column if not exists claim_notes text;
alter table public.draft_timesheet_entries add column if not exists claim_cost numeric(10,2) check (claim_cost is null or claim_cost >= 0);
alter table public.draft_timesheet_entries add column if not exists claim_amount_cents integer not null default 0 check (claim_amount_cents >= 0);
alter table public.draft_timesheet_entries add column if not exists claim_proof_name text;
alter table public.draft_timesheet_entries add column if not exists claim_image_path text;
alter table public.draft_timesheet_entries add column if not exists claim_proof_data_url text;
alter table public.draft_timesheet_entries add column if not exists claim_image_url text;
alter table public.draft_timesheet_entries add column if not exists calendar_color text;

alter table public.draft_timesheet_entries drop constraint if exists draft_timesheet_entries_type_check;
alter table public.draft_timesheet_entries
add constraint draft_timesheet_entries_type_check
check (type in ('School Coaching', 'Replacement', 'Claim', 'Camp', 'Private', 'Event', 'schoolCoaching', 'replacement', 'claim'));

alter table public.draft_timesheet_entries drop constraint if exists draft_timesheet_entries_calendar_color_check;
alter table public.draft_timesheet_entries
add constraint draft_timesheet_entries_calendar_color_check
check (
  calendar_color is null
  or calendar_color in (
    '#FFF689', '#F4D35E', '#FFB88A', '#FF9C5B', '#F67B45', '#FBC2C2',
    '#E39B99', '#CB7876', '#B4CFA4', '#8BA47C', '#62866C', '#A0C5E3',
    '#81B2D9', '#32769B', '#BBA6DD', '#8C7DA8', '#64557B', '#1E2136'
  )
);

create index if not exists draft_timesheet_entries_employee_status_date_idx
  on public.draft_timesheet_entries (employee_id, status, date);
create index if not exists draft_timesheet_entries_employee_date_idx
  on public.draft_timesheet_entries (employee_id, date);
create index if not exists draft_timesheet_entries_submission_id_idx
  on public.draft_timesheet_entries (submission_id);

drop trigger if exists draft_timesheet_entries_set_updated_at on public.draft_timesheet_entries;
create trigger draft_timesheet_entries_set_updated_at
before update on public.draft_timesheet_entries
for each row
execute function public.set_updated_at();

-- Submit one employee month as an atomic, trusted snapshot. Compensation is
-- always read from the manager-controlled profile; clients provide only a month.
drop function if exists public.submit_employee_monthly_payroll(date);
create or replace function public.submit_employee_monthly_payroll(requested_month date)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  caller_id uuid := auth.uid();
  period_start_date date;
  period_end_date date;
  configured_profile public.profiles%rowtype;
  created_submission public.payroll_submissions%rowtype;
  work_hours numeric := 0;
  base_total numeric := 0;
  reimbursement_total numeric := 0;
  included_entry_count integer := 0;
begin
  if caller_id is null then
    raise exception 'Authentication is required to submit payroll.'
      using errcode = '42501';
  end if;

  if requested_month is null then
    raise exception 'A payroll month is required.'
      using errcode = '22023';
  end if;

  period_start_date := date_trunc('month', requested_month)::date;
  period_end_date := (period_start_date + interval '1 month - 1 day')::date;

  select *
  into configured_profile
  from public.profiles
  where id = caller_id;

  if not found then
    raise exception 'Payroll profile was not found.'
      using errcode = 'P0002';
  end if;

  if configured_profile.pay_policy <> 'monthly_hourly'
    or configured_profile.seniority_level = 'trainee' then
    raise exception 'This profile is not configured for monthly hourly payroll.'
      using errcode = '42501';
  end if;

  if btrim(coalesce(configured_profile.full_name, '')) = ''
    or btrim(coalesce(configured_profile.bank_account_number, '')) = ''
    or configured_profile.hourly_rate <= 0 then
    raise exception 'Name, bank account details, and a manager-configured hourly rate are required.'
      using errcode = '22023';
  end if;

  select
    coalesce(sum(
      case
        when lower(d.type) not in ('claim', 'event') then d.hours
        else 0
      end
    ), 0),
    coalesce(sum(
      case
        when lower(d.type) not in ('claim', 'event')
        then d.hours * configured_profile.hourly_rate
        else 0
      end
    ), 0),
    coalesce(sum(
      case
        when lower(d.type) in ('claim', 'event')
        then case
          when coalesce(d.claim_amount_cents, 0) > 0
            then d.claim_amount_cents::numeric / 100
          else coalesce(d.claim_cost, 0)
        end
        else 0
      end
    ), 0),
    count(*)
  into work_hours, base_total, reimbursement_total, included_entry_count
  from public.draft_timesheet_entries d
  where d.employee_id = caller_id
    and d.status = 'active'
    and d.date between period_start_date and period_end_date;

  if included_entry_count = 0 then
    raise exception 'Add at least one active entry before submitting this month.'
      using errcode = '22023';
  end if;

  if exists (
    select 1
    from public.draft_timesheet_entries d
    where d.employee_id = caller_id
      and d.status = 'active'
      and d.date between period_start_date and period_end_date
      and lower(d.type) = 'claim'
      and btrim(coalesce(
        nullif(d.claim_image_url, ''),
        nullif(d.claim_image_path, ''),
        nullif(d.claim_proof_data_url, ''),
        ''
      )) = ''
  ) then
    raise exception 'Every claim needs a proof image before submission.'
      using errcode = '22023';
  end if;

  insert into public.payroll_submissions (
    employee_id,
    employee_name,
    bank_name,
    account_type,
    bank_account,
    month,
    month_label,
    period_type,
    period_start,
    period_end,
    pay_policy,
    hourly_rate,
    weekly_stipend_amount,
    promotion_hours_target,
    total_hours,
    base_pay,
    reimbursement_pay,
    total_pay
  )
  values (
    caller_id,
    configured_profile.full_name,
    configured_profile.bank_name,
    configured_profile.account_type,
    configured_profile.bank_account_number,
    to_char(period_start_date, 'YYYY-MM'),
    to_char(period_start_date, 'FMMonth YYYY'),
    'monthly',
    period_start_date,
    period_end_date,
    'monthly_hourly',
    configured_profile.hourly_rate,
    0,
    configured_profile.promotion_hours_target,
    round(work_hours, 2),
    round(base_total, 2),
    round(reimbursement_total, 2),
    round(base_total + reimbursement_total, 2)
  )
  returning * into created_submission;

  insert into public.payroll_entries (
    submission_id,
    school_name,
    date,
    type,
    start_time,
    end_time,
    hours,
    replacement_name,
    custom_rate,
    claim_notes,
    claim_image_url,
    calendar_color
  )
  select
    created_submission.id,
    d.school_name,
    d.date,
    d.type,
    case
      when d.hours > 0 and coalesce(d.start_time, '') ~ '^[0-9]{1,2}:[0-9]{2}'
        then d.start_time::time
      else null
    end,
    case
      when d.hours > 0 and coalesce(d.end_time, '') ~ '^[0-9]{1,2}:[0-9]{2}'
        then d.end_time::time
      else null
    end,
    d.hours,
    d.replacement_name,
    null,
    case
      when (
        case
          when coalesce(d.claim_amount_cents, 0) > 0
            then d.claim_amount_cents::numeric / 100
          else coalesce(d.claim_cost, 0)
        end
      ) > 0
      then '['
        || case when lower(d.type) = 'event' then 'EventCost' else 'ClaimCost' end
        || ':'
        || to_char(
          case
            when coalesce(d.claim_amount_cents, 0) > 0
              then d.claim_amount_cents::numeric / 100
            else coalesce(d.claim_cost, 0)
          end,
          'FM999999990.00'
        )
        || '] '
        || coalesce(nullif(d.notes, ''), d.claim_notes, '')
      else coalesce(nullif(d.notes, ''), d.claim_notes)
    end,
    coalesce(
      nullif(d.claim_image_url, ''),
      nullif(d.claim_image_path, ''),
      nullif(d.claim_proof_data_url, '')
    ),
    d.calendar_color
  from public.draft_timesheet_entries d
  where d.employee_id = caller_id
    and d.status = 'active'
    and d.date between period_start_date and period_end_date;

  update public.draft_timesheet_entries
  set status = 'submitted',
      submission_id = created_submission.id,
      updated_by = caller_id,
      updated_at = now()
  where employee_id = caller_id
    and status = 'active'
    and date between period_start_date and period_end_date;

  return jsonb_build_object(
    'id', created_submission.id,
    'month', created_submission.month,
    'month_label', created_submission.month_label,
    'employee_name', created_submission.employee_name,
    'total_hours', created_submission.total_hours,
    'base_pay', created_submission.base_pay,
    'reimbursement_pay', created_submission.reimbursement_pay,
    'total_pay', created_submission.total_pay,
    'entry_count', included_entry_count,
    'submitted_at', created_submission.submitted_at
  );
end;
$$;

revoke all on function public.submit_employee_monthly_payroll(date) from public;
revoke all on function public.submit_employee_monthly_payroll(date) from anon;
revoke all on function public.submit_employee_monthly_payroll(date) from authenticated;
grant execute on function public.submit_employee_monthly_payroll(date) to authenticated;

-- Submit one completed Monday-Sunday trainee week as an atomic, trusted snapshot.
-- The function reads the manager-controlled profile rate and never accepts pay
-- amounts from the browser.
drop function if exists public.submit_trainee_weekly_payroll(date);
create or replace function public.submit_trainee_weekly_payroll(
  requested_period_start date
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  caller_id uuid := auth.uid();
  requested_period_end date := requested_period_start + 6;
  singapore_today date := (now() at time zone 'Asia/Singapore')::date;
  configured_profile public.profiles%rowtype;
  created_submission public.payroll_submissions%rowtype;
  qualifying_work_hours numeric := 0;
  reimbursement_total numeric := 0;
  included_entry_count integer := 0;
  period_label text;
begin
  if caller_id is null then
    raise exception 'Authentication is required to submit trainee payroll.'
      using errcode = '42501';
  end if;

  if requested_period_start is null
    or extract(isodow from requested_period_start) <> 1 then
    raise exception 'Trainee payroll weeks must start on Monday.'
      using errcode = '22023';
  end if;

  if singapore_today <= requested_period_end then
    raise exception 'This trainee payroll week has not ended yet.'
      using errcode = '22023';
  end if;

  select *
  into configured_profile
  from public.profiles
  where id = caller_id;

  if not found then
    raise exception 'Payroll profile was not found.'
      using errcode = 'P0002';
  end if;

  if configured_profile.seniority_level <> 'trainee'
    or configured_profile.pay_policy <> 'weekly_stipend' then
    raise exception 'This profile is not configured for trainee weekly stipend payroll.'
      using errcode = '42501';
  end if;

  if btrim(coalesce(configured_profile.full_name, '')) = ''
    or btrim(coalesce(configured_profile.bank_account_number, '')) = '' then
    raise exception 'Name and bank account details are required before submission.'
      using errcode = '22023';
  end if;

  select
    coalesce(sum(
      case
        when d.hours > 0 and lower(d.type) <> 'claim' then d.hours
        else 0
      end
    ), 0),
    coalesce(sum(
      case
        when lower(d.type) in ('claim', 'event')
        then case
          when coalesce(d.claim_amount_cents, 0) > 0
            then d.claim_amount_cents::numeric / 100
          else coalesce(d.claim_cost, 0)
        end
        else 0
      end
    ), 0),
    count(*)
  into qualifying_work_hours, reimbursement_total, included_entry_count
  from public.draft_timesheet_entries d
  where d.employee_id = caller_id
    and d.status = 'active'
    and d.date between requested_period_start and requested_period_end;

  if qualifying_work_hours <= 0 then
    raise exception 'Add at least one positive-hour work entry before submitting this week.'
      using errcode = '22023';
  end if;

  if exists (
    select 1
    from public.draft_timesheet_entries d
    where d.employee_id = caller_id
      and d.status = 'active'
      and d.date between requested_period_start and requested_period_end
      and lower(d.type) = 'claim'
      and btrim(coalesce(
        nullif(d.claim_image_url, ''),
        nullif(d.claim_image_path, ''),
        nullif(d.claim_proof_data_url, ''),
        ''
      )) = ''
  ) then
    raise exception 'Every claim needs a proof image before submission.'
      using errcode = '22023';
  end if;

  period_label := case
    when extract(year from requested_period_start) <> extract(year from requested_period_end)
      then to_char(requested_period_start, 'FMDD Mon YYYY')
        || '–'
        || to_char(requested_period_end, 'FMDD Mon YYYY')
    when extract(month from requested_period_start) <> extract(month from requested_period_end)
      then to_char(requested_period_start, 'FMDD Mon')
        || '–'
        || to_char(requested_period_end, 'FMDD Mon YYYY')
    else to_char(requested_period_start, 'FMDD')
      || '–'
      || to_char(requested_period_end, 'FMDD Mon YYYY')
  end;

  insert into public.payroll_submissions (
    employee_id,
    employee_name,
    bank_name,
    account_type,
    bank_account,
    month,
    month_label,
    period_type,
    period_start,
    period_end,
    pay_policy,
    hourly_rate,
    weekly_stipend_amount,
    promotion_hours_target,
    total_hours,
    base_pay,
    reimbursement_pay,
    total_pay
  )
  values (
    caller_id,
    configured_profile.full_name,
    configured_profile.bank_name,
    configured_profile.account_type,
    configured_profile.bank_account_number,
    to_char(requested_period_start, 'YYYY-MM'),
    period_label,
    'weekly',
    requested_period_start,
    requested_period_end,
    'weekly_stipend',
    0,
    configured_profile.weekly_stipend_amount,
    configured_profile.promotion_hours_target,
    qualifying_work_hours,
    configured_profile.weekly_stipend_amount,
    reimbursement_total,
    configured_profile.weekly_stipend_amount + reimbursement_total
  )
  returning * into created_submission;

  insert into public.payroll_entries (
    submission_id,
    school_name,
    date,
    type,
    start_time,
    end_time,
    hours,
    replacement_name,
    custom_rate,
    claim_notes,
    claim_image_url,
    calendar_color
  )
  select
    created_submission.id,
    d.school_name,
    d.date,
    d.type,
    case
      when d.hours > 0 and coalesce(d.start_time, '') ~ '^[0-9]{1,2}:[0-9]{2}'
        then d.start_time::time
      else null
    end,
    case
      when d.hours > 0 and coalesce(d.end_time, '') ~ '^[0-9]{1,2}:[0-9]{2}'
        then d.end_time::time
      else null
    end,
    d.hours,
    d.replacement_name,
    d.custom_rate,
    case
      when (
        case
          when coalesce(d.claim_amount_cents, 0) > 0
            then d.claim_amount_cents::numeric / 100
          else coalesce(d.claim_cost, 0)
        end
      ) > 0
      then '['
        || case when lower(d.type) = 'event' then 'EventCost' else 'ClaimCost' end
        || ':'
        || to_char(
          case
            when coalesce(d.claim_amount_cents, 0) > 0
              then d.claim_amount_cents::numeric / 100
            else coalesce(d.claim_cost, 0)
          end,
          'FM999999990.00'
        )
        || '] '
        || coalesce(nullif(d.notes, ''), d.claim_notes, '')
      else coalesce(nullif(d.notes, ''), d.claim_notes)
    end,
    coalesce(
      nullif(d.claim_image_url, ''),
      nullif(d.claim_image_path, ''),
      nullif(d.claim_proof_data_url, '')
    ),
    d.calendar_color
  from public.draft_timesheet_entries d
  where d.employee_id = caller_id
    and d.status = 'active'
    and d.date between requested_period_start and requested_period_end;

  update public.draft_timesheet_entries
  set status = 'submitted',
      submission_id = created_submission.id,
      updated_by = caller_id,
      updated_at = now()
  where employee_id = caller_id
    and status = 'active'
    and date between requested_period_start and requested_period_end;

  return jsonb_build_object(
    'id', created_submission.id,
    'month', created_submission.month,
    'month_label', created_submission.month_label,
    'period_start', created_submission.period_start,
    'period_end', created_submission.period_end,
    'total_hours', created_submission.total_hours,
    'base_pay', created_submission.base_pay,
    'reimbursement_pay', created_submission.reimbursement_pay,
    'total_pay', created_submission.total_pay,
    'entry_count', included_entry_count,
    'submitted_at', created_submission.submitted_at
  );
end;
$$;

revoke all on function public.submit_trainee_weekly_payroll(date) from public;
revoke all on function public.submit_trainee_weekly_payroll(date) from anon;
revoke all on function public.submit_trainee_weekly_payroll(date) from authenticated;
grant execute on function public.submit_trainee_weekly_payroll(date) to authenticated;

-- -------------------------------------------------------------------
-- 5) Quick-add templates table
-- -------------------------------------------------------------------
-- Employee-owned shortcuts for recurring school coaching sessions.
create table if not exists public.quick_add_templates (
  id uuid primary key default gen_random_uuid(),
  employee_id uuid not null references public.profiles(id) on delete cascade,
  school_name text not null,
  weekday integer not null check (weekday between 0 and 6),
  start_time text not null,
  hours numeric(10,2) not null check (hours > 0),
  calendar_color text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

comment on table public.quick_add_templates is 'Employee-owned composer shortcuts for School Coaching draft entries.';
comment on column public.quick_add_templates.weekday is 'JavaScript weekday number: 0 Sunday through 6 Saturday.';

create index if not exists quick_add_templates_employee_weekday_idx
  on public.quick_add_templates (employee_id, weekday, start_time);
create unique index if not exists quick_add_templates_employee_unique_idx
  on public.quick_add_templates (employee_id, lower(btrim(school_name)), weekday, start_time, hours);

alter table public.quick_add_templates add column if not exists calendar_color text;
alter table public.quick_add_templates drop constraint if exists quick_add_templates_calendar_color_check;
alter table public.quick_add_templates
add constraint quick_add_templates_calendar_color_check
check (
  calendar_color is null
  or calendar_color in (
    '#FFF689', '#F4D35E', '#FFB88A', '#FF9C5B', '#F67B45', '#FBC2C2',
    '#E39B99', '#CB7876', '#B4CFA4', '#8BA47C', '#62866C', '#A0C5E3',
    '#81B2D9', '#32769B', '#BBA6DD', '#8C7DA8', '#64557B', '#1E2136'
  )
);

drop trigger if exists quick_add_templates_set_updated_at on public.quick_add_templates;
create trigger quick_add_templates_set_updated_at
before update on public.quick_add_templates
for each row
execute function public.set_updated_at();

revoke all on public.quick_add_templates from anon, authenticated;
grant select, insert, delete on public.quick_add_templates to authenticated;

-- -------------------------------------------------------------------
-- 6) Employee notices tables
-- -------------------------------------------------------------------
-- Read-only in-app notices sent by managers/webadmins to employees.
create table if not exists public.employee_notices (
  id uuid primary key default gen_random_uuid(),
  created_by uuid references public.profiles(id) on delete set null,
  title text not null,
  body text not null,
  notice_type text not null default 'manual' check (notice_type in ('manual', 'payment', 'system')),
  related_submission_id uuid references public.payroll_submissions(id) on delete set null,
  created_at timestamptz not null default now()
);

comment on table public.employee_notices is 'Manager and system notices delivered inside the employee dashboard.';
comment on column public.employee_notices.notice_type is 'Allowed values: manual, payment, system.';

create table if not exists public.employee_notice_recipients (
  notice_id uuid not null references public.employee_notices(id) on delete cascade,
  employee_id uuid not null references public.profiles(id) on delete cascade,
  read_at timestamptz,
  primary key (notice_id, employee_id)
);

comment on table public.employee_notice_recipients is 'Delivery and read status for employee dashboard notices.';

create index if not exists employee_notices_created_at_idx
  on public.employee_notices (created_at desc);
create index if not exists employee_notices_related_submission_id_idx
  on public.employee_notices (related_submission_id);
create index if not exists employee_notice_recipients_employee_read_idx
  on public.employee_notice_recipients (employee_id, read_at, notice_id);

revoke all on public.employee_notices from anon, authenticated;
revoke all on public.employee_notice_recipients from anon, authenticated;
grant select, insert on public.employee_notices to authenticated;
grant select, insert on public.employee_notice_recipients to authenticated;
grant update (read_at) on public.employee_notice_recipients to authenticated;

-- -------------------------------------------------------------------
-- 7) Enable RLS
-- -------------------------------------------------------------------
alter table public.profiles enable row level security;
alter table public.payroll_submissions enable row level security;
alter table public.payroll_entries enable row level security;
alter table public.draft_timesheet_entries enable row level security;
alter table public.quick_add_templates enable row level security;
alter table public.employee_notices enable row level security;
alter table public.employee_notice_recipients enable row level security;

-- -------------------------------------------------------------------
-- 8) Profiles RLS policies
-- -------------------------------------------------------------------
-- Employees can read their own profile.
drop policy if exists "profiles_select_own" on public.profiles;
create policy "profiles_select_own"
on public.profiles
for select
to authenticated
using (id = auth.uid());

-- Managers and webadmins can read all profiles.
drop policy if exists "profiles_select_admin_all" on public.profiles;
drop policy if exists "profiles_select_manager_all" on public.profiles;
create policy "profiles_select_admin_all"
on public.profiles
for select
to authenticated
using (authz.has_app_role(array['manager', 'webadmin']));

-- Employees can create their own profile as employee.
-- This prevents self-assigning manager at insert time.
drop policy if exists "profiles_insert_self_employee" on public.profiles;
create policy "profiles_insert_self_employee"
on public.profiles
for insert
to authenticated
with check (
  id = auth.uid()
  and role = 'employee'
);

-- Employees can update their own row only while role remains employee.
-- This allows full_name edits but blocks promoting self to manager.
drop policy if exists "profiles_update_own_any_role" on public.profiles;
drop policy if exists "profiles_update_own_employee_only" on public.profiles;
create policy "profiles_update_own_employee_only"
on public.profiles
for update
to authenticated
using (id = auth.uid())
with check (
  id = auth.uid()
  and role = 'employee'
);

-- Managers can also update only their own profile row while remaining manager.
drop policy if exists "profiles_update_own_manager_only" on public.profiles;
create policy "profiles_update_own_manager_only"
on public.profiles
for update
to authenticated
using (id = auth.uid())
with check (
  id = auth.uid()
  and role = 'manager'
);

-- Webadmins can update any profile row.
drop policy if exists "profiles_update_webadmin_all" on public.profiles;
create policy "profiles_update_webadmin_all"
on public.profiles
for update
to authenticated
using (authz.has_app_role(array['webadmin']))
with check (authz.has_app_role(array['webadmin']));

-- -------------------------------------------------------------------
-- 9) Payroll submissions RLS policies
-- -------------------------------------------------------------------
-- Employees can insert their own monthly submissions. Employee-authored monthly
-- rates and totals are an intentional product feature.
drop policy if exists "submissions_insert_own" on public.payroll_submissions;
grant insert on public.payroll_submissions to authenticated;
create policy "submissions_insert_own"
on public.payroll_submissions
for insert
to authenticated
with check (employee_id = auth.uid());

-- Employees can read their own submissions.
drop policy if exists "submissions_select_own" on public.payroll_submissions;
create policy "submissions_select_own"
on public.payroll_submissions
for select
to authenticated
using (employee_id = auth.uid());

-- Managers and webadmins can read all submissions.
drop policy if exists "submissions_select_admin_all" on public.payroll_submissions;
drop policy if exists "submissions_select_manager_all" on public.payroll_submissions;
create policy "submissions_select_admin_all"
on public.payroll_submissions
for select
to authenticated
using (authz.has_app_role(array['manager', 'webadmin']));

-- Managers and webadmins can delete only unpaid submissions.
drop policy if exists "submissions_delete_admin_all" on public.payroll_submissions;
drop policy if exists "submissions_delete_manager_all" on public.payroll_submissions;
drop policy if exists "payroll_submissions_manager_delete_unpaid" on public.payroll_submissions;
create policy "payroll_submissions_manager_delete_unpaid"
on public.payroll_submissions
for delete
to authenticated
using (
  paid_at is null
  and authz.has_app_role(array['manager', 'webadmin'])
);

-- Employees can remove their own submitted month only while it is unpaid.
drop policy if exists "submissions_delete_own_unpaid" on public.payroll_submissions;
create policy "submissions_delete_own_unpaid"
on public.payroll_submissions
for delete
to authenticated
using (
  employee_id = auth.uid()
  and paid_at is null
);

-- Managers and webadmins can mark a submission as paid.
drop policy if exists "submissions_update_paid_admin_all" on public.payroll_submissions;
drop policy if exists "submissions_update_paid_manager_all" on public.payroll_submissions;
drop policy if exists "payroll_submissions_manager_mark_paid" on public.payroll_submissions;
create policy "payroll_submissions_manager_mark_paid"
on public.payroll_submissions
for update
to authenticated
using (
  paid_at is null
  and authz.has_app_role(array['manager', 'webadmin'])
)
with check (
  paid_at is not null
  and paid_by = auth.uid()
  and authz.has_app_role(array['manager', 'webadmin'])
);

-- Managers and webadmins can refresh totals after correcting submitted rows.
drop policy if exists "submissions_update_totals_admin_all" on public.payroll_submissions;
drop policy if exists "submissions_update_totals_manager_all" on public.payroll_submissions;
drop policy if exists "payroll_submissions_manager_update_unpaid" on public.payroll_submissions;
create policy "payroll_submissions_manager_update_unpaid"
on public.payroll_submissions
for update
to authenticated
using (
  paid_at is null
  and authz.has_app_role(array['manager', 'webadmin'])
)
with check (
  paid_at is null
  and authz.has_app_role(array['manager', 'webadmin'])
);

-- -------------------------------------------------------------------
-- 10) Payroll entries RLS policies
-- -------------------------------------------------------------------
-- Employees can insert entries only into their own submissions.
drop policy if exists "entries_insert_for_own_submission" on public.payroll_entries;
grant insert on public.payroll_entries to authenticated;
create policy "entries_insert_for_own_submission"
on public.payroll_entries
for insert
to authenticated
with check (
  exists (
    select 1
    from public.payroll_submissions s
    where s.id = submission_id
      and s.employee_id = auth.uid()
  )
);

-- Employees can read entries only from their own submissions.
drop policy if exists "entries_select_for_own_submission" on public.payroll_entries;
create policy "entries_select_for_own_submission"
on public.payroll_entries
for select
to authenticated
using (
  exists (
    select 1
    from public.payroll_submissions s
    where s.id = submission_id
      and s.employee_id = auth.uid()
  )
);

-- Managers and webadmins can read all entries.
drop policy if exists "entries_select_admin_all" on public.payroll_entries;
drop policy if exists "entries_select_manager_all" on public.payroll_entries;
create policy "entries_select_admin_all"
on public.payroll_entries
for select
to authenticated
using (authz.has_app_role(array['manager', 'webadmin']));

-- Managers and webadmins can delete entries only while the parent is unpaid.
drop policy if exists "entries_delete_admin_all" on public.payroll_entries;
drop policy if exists "entries_delete_manager_all" on public.payroll_entries;
drop policy if exists "entries_delete_admin_unpaid" on public.payroll_entries;
create policy "entries_delete_admin_unpaid"
on public.payroll_entries
for delete
to authenticated
using (
  authz.has_app_role(array['manager', 'webadmin'])
  and exists (
    select 1
    from public.payroll_submissions s
    where s.id = submission_id
      and s.paid_at is null
  )
);

-- Managers and webadmins can correct entry details only before payment.
drop policy if exists "entries_update_admin_all" on public.payroll_entries;
drop policy if exists "entries_update_manager_all" on public.payroll_entries;
drop policy if exists "entries_update_admin_unpaid" on public.payroll_entries;
create policy "entries_update_admin_unpaid"
on public.payroll_entries
for update
to authenticated
using (
  authz.has_app_role(array['manager', 'webadmin'])
  and exists (
    select 1
    from public.payroll_submissions s
    where s.id = submission_id
      and s.paid_at is null
  )
)
with check (
  authz.has_app_role(array['manager', 'webadmin'])
  and exists (
    select 1
    from public.payroll_submissions s
    where s.id = submission_id
      and s.paid_at is null
  )
);

-- -------------------------------------------------------------------
-- 11) Draft timesheet entries RLS policies
-- -------------------------------------------------------------------
drop policy if exists "draft_entries_select_own" on public.draft_timesheet_entries;
create policy "draft_entries_select_own"
on public.draft_timesheet_entries
for select
to authenticated
using (employee_id = auth.uid());

drop policy if exists "draft_entries_select_admin_all" on public.draft_timesheet_entries;
create policy "draft_entries_select_admin_all"
on public.draft_timesheet_entries
for select
to authenticated
using (authz.has_app_role(array['manager', 'webadmin']));

drop policy if exists "draft_entries_insert_own_active" on public.draft_timesheet_entries;
create policy "draft_entries_insert_own_active"
on public.draft_timesheet_entries
for insert
to authenticated
with check (
  employee_id = auth.uid()
  and coalesce(created_by, auth.uid()) = auth.uid()
  and coalesce(updated_by, auth.uid()) = auth.uid()
  and status = 'active'
);

drop policy if exists "draft_entries_update_own_active" on public.draft_timesheet_entries;
create policy "draft_entries_update_own_active"
on public.draft_timesheet_entries
for update
to authenticated
using (
  employee_id = auth.uid()
  and status = 'active'
)
with check (
  employee_id = auth.uid()
  and coalesce(updated_by, auth.uid()) = auth.uid()
  and status in ('active', 'submitted')
);

drop policy if exists "draft_entries_unlock_own_unpaid_submission" on public.draft_timesheet_entries;
create policy "draft_entries_unlock_own_unpaid_submission"
on public.draft_timesheet_entries
for update
to authenticated
using (
  employee_id = auth.uid()
  and status = 'submitted'
  and exists (
    select 1
    from public.payroll_submissions s
    where s.id = submission_id
      and s.employee_id = auth.uid()
      and s.paid_at is null
  )
)
with check (
  employee_id = auth.uid()
  and status = 'active'
  and submission_id is null
  and coalesce(updated_by, auth.uid()) = auth.uid()
);

drop policy if exists "draft_entries_delete_own_active" on public.draft_timesheet_entries;
create policy "draft_entries_delete_own_active"
on public.draft_timesheet_entries
for delete
to authenticated
using (
  employee_id = auth.uid()
  and status = 'active'
);

drop policy if exists "draft_entries_insert_admin_lessons" on public.draft_timesheet_entries;
create policy "draft_entries_insert_admin_lessons"
on public.draft_timesheet_entries
for insert
to authenticated
with check (
  status = 'active'
  and type in ('School Coaching', 'Replacement', 'Claim', 'Camp', 'Private', 'Event', 'schoolCoaching', 'replacement', 'claim')
  and coalesce(created_by, auth.uid()) = auth.uid()
  and coalesce(updated_by, auth.uid()) = auth.uid()
  and authz.has_app_role(array['manager', 'webadmin'])
);

drop policy if exists "draft_entries_update_admin_lessons" on public.draft_timesheet_entries;
create policy "draft_entries_update_admin_lessons"
on public.draft_timesheet_entries
for update
to authenticated
using (
  status = 'active'
  and type in ('School Coaching', 'Replacement', 'Claim', 'Camp', 'Private', 'Event', 'schoolCoaching', 'replacement', 'claim')
  and authz.has_app_role(array['manager', 'webadmin'])
)
with check (
  status = 'active'
  and type in ('School Coaching', 'Replacement', 'Claim', 'Camp', 'Private', 'Event', 'schoolCoaching', 'replacement', 'claim')
  and coalesce(updated_by, auth.uid()) = auth.uid()
  and authz.has_app_role(array['manager', 'webadmin'])
);

drop policy if exists "draft_entries_delete_admin_lessons" on public.draft_timesheet_entries;
create policy "draft_entries_delete_admin_lessons"
on public.draft_timesheet_entries
for delete
to authenticated
using (
  status = 'active'
  and type in ('School Coaching', 'Replacement', 'Claim', 'Camp', 'Private', 'Event', 'schoolCoaching', 'replacement', 'claim')
  and authz.has_app_role(array['manager', 'webadmin'])
);

-- -------------------------------------------------------------------
-- 12) Quick-add templates RLS policies
-- -------------------------------------------------------------------
drop policy if exists "quick_add_templates_select_own" on public.quick_add_templates;
create policy "quick_add_templates_select_own"
on public.quick_add_templates
for select
to authenticated
using (employee_id = (select auth.uid()));

drop policy if exists "quick_add_templates_insert_own" on public.quick_add_templates;
create policy "quick_add_templates_insert_own"
on public.quick_add_templates
for insert
to authenticated
with check (employee_id = (select auth.uid()));

drop policy if exists "quick_add_templates_delete_own" on public.quick_add_templates;
create policy "quick_add_templates_delete_own"
on public.quick_add_templates
for delete
to authenticated
using (employee_id = (select auth.uid()));

-- -------------------------------------------------------------------
-- 13) Employee notices RLS policies
-- -------------------------------------------------------------------
drop policy if exists "employee_notices_select_recipient" on public.employee_notices;
create policy "employee_notices_select_recipient"
on public.employee_notices
for select
to authenticated
using (
  authz.has_app_role(array['manager', 'webadmin'])
  or exists (
    select 1
    from public.employee_notice_recipients r
    where r.notice_id = employee_notices.id
      and r.employee_id = auth.uid()
  )
);

drop policy if exists "employee_notices_insert_admin" on public.employee_notices;
create policy "employee_notices_insert_admin"
on public.employee_notices
for insert
to authenticated
with check (
  created_by = auth.uid()
  and authz.has_app_role(array['manager', 'webadmin'])
);

drop policy if exists "employee_notice_recipients_select_own_or_admin" on public.employee_notice_recipients;
create policy "employee_notice_recipients_select_own_or_admin"
on public.employee_notice_recipients
for select
to authenticated
using (
  employee_id = auth.uid()
  or authz.has_app_role(array['manager', 'webadmin'])
);

drop policy if exists "employee_notice_recipients_insert_admin" on public.employee_notice_recipients;
create policy "employee_notice_recipients_insert_admin"
on public.employee_notice_recipients
for insert
to authenticated
with check (authz.has_app_role(array['manager', 'webadmin']));

drop policy if exists "employee_notice_recipients_update_own_read_at" on public.employee_notice_recipients;
create policy "employee_notice_recipients_update_own_read_at"
on public.employee_notice_recipients
for update
to authenticated
using (employee_id = auth.uid())
with check (employee_id = auth.uid());

-- -------------------------------------------------------------------
-- 14) Account approval
-- -------------------------------------------------------------------
-- New accounts can sign up and complete their profile, but cannot read or
-- write any timesheet, payroll or notice data until a webadmin approves them.
-- Accounts that already had a profile when this was introduced keep access.
do $$
begin
  if not exists (
    select 1
    from information_schema.columns
    where table_schema = 'public'
      and table_name = 'profiles'
      and column_name = 'approved_at'
  ) then
    alter table public.profiles add column approved_at timestamptz;
    update public.profiles set approved_at = now();
  end if;
end;
$$;

alter table public.profiles
  add column if not exists approved_by uuid references public.profiles(id) on delete set null;

comment on column public.profiles.approved_at is 'When a webadmin approved this account. Null means the account is waiting for approval and has no data access.';
comment on column public.profiles.approved_by is 'Webadmin who approved the account. Null for accounts that predate approval.';

-- Approval can only be changed by trusted database roles, which in practice
-- means the security-definer RPC below. Anything a signed-in user sends for
-- these columns is discarded.
create or replace function public.protect_profile_approval()
returns trigger
language plpgsql
set search_path = pg_catalog, public
as $$
begin
  if current_user not in ('postgres', 'service_role', 'supabase_admin') then
    if tg_op = 'INSERT' then
      new.approved_at := null;
      new.approved_by := null;
    else
      new.approved_at := old.approved_at;
      new.approved_by := old.approved_by;
    end if;
  end if;
  return new;
end;
$$;

revoke all on function public.protect_profile_approval() from public;
revoke all on function public.protect_profile_approval() from anon;
revoke all on function public.protect_profile_approval() from authenticated;

drop trigger if exists profiles_protect_approval on public.profiles;
create trigger profiles_protect_approval
before insert or update on public.profiles
for each row execute function public.protect_profile_approval();

create or replace function authz.is_approved()
returns boolean
language sql
stable
security definer
set search_path = pg_catalog, public
as $$
  select exists (
    select 1
    from public.profiles as p
    where p.id = auth.uid()
      and p.approved_at is not null
  )
$$;

revoke all on function authz.is_approved() from public;
revoke all on function authz.is_approved() from anon;
grant execute on function authz.is_approved() to authenticated;
grant execute on function authz.is_approved() to service_role;

-- Restrictive policies are ANDed with every existing policy, so an unapproved
-- account is refused whatever else would have allowed the row.
drop policy if exists "approved_accounts_only" on public.draft_timesheet_entries;
create policy "approved_accounts_only"
on public.draft_timesheet_entries
as restrictive
for all
to authenticated
using ((select authz.is_approved()))
with check ((select authz.is_approved()));

drop policy if exists "approved_accounts_only" on public.payroll_submissions;
create policy "approved_accounts_only"
on public.payroll_submissions
as restrictive
for all
to authenticated
using ((select authz.is_approved()))
with check ((select authz.is_approved()));

drop policy if exists "approved_accounts_only" on public.payroll_entries;
create policy "approved_accounts_only"
on public.payroll_entries
as restrictive
for all
to authenticated
using ((select authz.is_approved()))
with check ((select authz.is_approved()));

drop policy if exists "approved_accounts_only" on public.quick_add_templates;
create policy "approved_accounts_only"
on public.quick_add_templates
as restrictive
for all
to authenticated
using ((select authz.is_approved()))
with check ((select authz.is_approved()));

drop policy if exists "approved_accounts_only" on public.employee_notices;
create policy "approved_accounts_only"
on public.employee_notices
as restrictive
for all
to authenticated
using ((select authz.is_approved()))
with check ((select authz.is_approved()));

drop policy if exists "approved_accounts_only" on public.employee_notice_recipients;
create policy "approved_accounts_only"
on public.employee_notice_recipients
as restrictive
for all
to authenticated
using ((select authz.is_approved()))
with check ((select authz.is_approved()));

-- Submission RPCs are security definer and bypass RLS, so the owner of every
-- new submission is checked here as well.
create or replace function public.require_approved_submission_owner()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not exists (
    select 1
    from public.profiles as p
    where p.id = new.employee_id
      and p.approved_at is not null
  ) then
    raise exception 'This account is waiting for approval.'
      using errcode = '42501';
  end if;
  return new;
end;
$$;

revoke all on function public.require_approved_submission_owner() from public;
revoke all on function public.require_approved_submission_owner() from anon;
revoke all on function public.require_approved_submission_owner() from authenticated;

drop trigger if exists payroll_submissions_require_approved on public.payroll_submissions;
create trigger payroll_submissions_require_approved
before insert on public.payroll_submissions
for each row execute function public.require_approved_submission_owner();

-- Webadmin-only approval. Removing approval is also supported, except for
-- webadmin accounts (including your own), so the directory cannot lock itself out.
drop function if exists public.set_profile_approval(uuid, boolean);
create or replace function public.set_profile_approval(
  target_profile_id uuid,
  is_approved boolean
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  target_role text;
  current_approved_at timestamptz;
  new_approved_at timestamptz;
begin
  if not authz.has_app_role(array['webadmin']) or not authz.is_approved() then
    raise exception 'Only webadmins can approve accounts.'
      using errcode = '42501';
  end if;

  if is_approved is null then
    raise exception 'Approval must be true or false.'
      using errcode = '22023';
  end if;

  select role, approved_at
  into target_role, current_approved_at
  from public.profiles
  where id = target_profile_id
  for update;

  if not found then
    raise exception 'Profile was not found.'
      using errcode = 'P0002';
  end if;

  if not is_approved and (target_role = 'webadmin' or target_profile_id = auth.uid()) then
    raise exception 'A webadmin account cannot have its approval removed. Change its role first.'
      using errcode = '22023';
  end if;

  if is_approved then
    new_approved_at := coalesce(current_approved_at, now());
    update public.profiles
    set approved_at = new_approved_at,
        approved_by = case when current_approved_at is null then auth.uid() else approved_by end
    where id = target_profile_id;
  else
    new_approved_at := null;
    update public.profiles
    set approved_at = null,
        approved_by = null
    where id = target_profile_id;
  end if;

  return jsonb_build_object(
    'id', target_profile_id,
    'approved_at', new_approved_at
  );
end;
$$;

revoke all on function public.set_profile_approval(uuid, boolean) from public;
revoke all on function public.set_profile_approval(uuid, boolean) from anon;
revoke all on function public.set_profile_approval(uuid, boolean) from authenticated;
grant execute on function public.set_profile_approval(uuid, boolean) to authenticated;

drop function if exists public.is_manager(uuid);
drop function if exists public.current_user_has_role(text[]);
drop function if exists public.has_app_role(uuid, text[]);
drop function if exists public.has_app_role(text[]);
drop function if exists public.current_profile_role();

commit;

-- -------------------------------------------------------------------
-- Notes:
-- 1) Promote managers by running a trusted SQL update in Supabase:
--      update public.profiles set role = 'manager' where id = '<user-uuid>';
-- 2) Keep using the anon key in browser code; never expose service_role key.
-- -------------------------------------------------------------------
