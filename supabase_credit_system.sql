-- PenPaper Studio — Supabase Credit Wallet Schema, Waterfall RPC & RLS Policies
-- Run in Supabase SQL Editor.
--
-- Credit Model (aligned with index.html):
--   - Daily Free Allowance: 10 credits/day, resets every 24h (no rollover).
--   - One-Time Never-Expiring Packs:
--       * Starter: 40 credits  (₹49  / $1.49)
--       * Standard: 100 credits (₹99  / $2.99)
--       * Pro Pack: 250 credits (₹199 / $5.99)
--   - Waterfall Deduction Order: daily_free -> monthly_pro -> rollover_pro -> topup
--   - Action Costs:
--       * 1 credit : 300 DPI A4 page/card export or Math OCR scan
--       * 2 credits: 600 DPI export
--       * 0 credits: typing, handwriting rhythm, circuit diagrams, live preview

create extension if not exists pgcrypto;

-- 1. User Profiles & Credit Buckets
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  email text,
  plan text not null default 'free' check (plan in ('free', 'pro')),
  daily_free_credits integer not null default 10 check (daily_free_credits >= 0),
  daily_reset_at timestamptz not null default (now() + interval '24 hours'),
  monthly_pro_credits integer not null default 0 check (monthly_pro_credits >= 0),
  rollover_pro_credits integer not null default 0 check (rollover_pro_credits >= 0),
  topup_credits integer not null default 0 check (topup_credits >= 0),
  stripe_customer_id text,
  updated_at timestamptz not null default now()
);

-- 2. Immutable Credit Ledger (with Idempotency Key)
create table if not exists public.credit_ledger (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  idempotency_key text not null,
  delta integer not null,
  reason text not null,
  bucket_breakdown jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  constraint credit_ledger_user_idem_unique unique (user_id, idempotency_key)
);

create index if not exists idx_credit_ledger_user_created
  on public.credit_ledger (user_id, created_at desc);

create index if not exists idx_profiles_stripe_customer
  on public.profiles (stripe_customer_id)
  where stripe_customer_id is not null;

-- 3. Row-Level Security (RLS)
alter table public.profiles enable row level security;
alter table public.credit_ledger enable row level security;

drop policy if exists "Users can read own profile" on public.profiles;
create policy "Users can read own profile"
  on public.profiles for select
  using (auth.uid() = id);

drop policy if exists "Users can read own credit ledger" on public.credit_ledger;
create policy "Users can read own credit ledger"
  on public.credit_ledger for select
  using (auth.uid() = user_id);

-- 4. Atomic Waterfall Deduction RPC (daily_free -> monthly_pro -> rollover_pro -> topup)
create or replace function public.spend_credits_waterfall(
  p_user_id uuid,
  p_cost integer,
  p_reason text,
  p_idempotency_key text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_prof public.profiles%rowtype;
  v_existing public.credit_ledger%rowtype;
  v_rem integer;
  v_take_daily integer := 0;
  v_take_monthly integer := 0;
  v_take_rollover integer := 0;
  v_take_topup integer := 0;
  v_total integer;
begin
  if p_cost is null or p_cost <= 0 then
    raise exception 'Cost must be a positive integer';
  end if;

  -- Idempotency check
  select * into v_existing
  from public.credit_ledger
  where user_id = p_user_id and idempotency_key = p_idempotency_key;

  if found then
    select * into v_prof from public.profiles where id = p_user_id;
    return jsonb_build_object(
      'ok', true,
      'idempotent_replay', true,
      'wallet', jsonb_build_object(
        'plan', v_prof.plan,
        'dailyFree', v_prof.daily_free_credits,
        'dailyResetAt', v_prof.daily_reset_at,
        'monthlyPro', v_prof.monthly_pro_credits,
        'rolloverPro', v_prof.rollover_pro_credits,
        'topup', v_prof.topup_credits
      )
    );
  end if;

  -- Lock profile row for atomic waterfall deduction
  select * into v_prof
  from public.profiles
  where id = p_user_id
  for update;

  if not found then
    raise exception 'Profile not found';
  end if;

  -- Refresh 24h daily free allowance if expired
  if now() >= v_prof.daily_reset_at then
    v_prof.daily_free_credits := 10;
    v_prof.daily_reset_at := now() + interval '24 hours';
  end if;

  v_total := v_prof.daily_free_credits + v_prof.monthly_pro_credits + v_prof.rollover_pro_credits + v_prof.topup_credits;
  if v_total < p_cost then
    return jsonb_build_object(
      'ok', false,
      'error', 'INSUFFICIENT_CREDITS',
      'available', v_total,
      'required', p_cost
    );
  end if;

  v_rem := p_cost;
  v_take_daily := least(v_prof.daily_free_credits, v_rem);
  v_prof.daily_free_credits := v_prof.daily_free_credits - v_take_daily;
  v_rem := v_rem - v_take_daily;

  if v_rem > 0 then
    v_take_monthly := least(v_prof.monthly_pro_credits, v_rem);
    v_prof.monthly_pro_credits := v_prof.monthly_pro_credits - v_take_monthly;
    v_rem := v_rem - v_take_monthly;
  end if;

  if v_rem > 0 then
    v_take_rollover := least(v_prof.rollover_pro_credits, v_rem);
    v_prof.rollover_pro_credits := v_prof.rollover_pro_credits - v_take_rollover;
    v_rem := v_rem - v_take_rollover;
  end if;

  if v_rem > 0 then
    v_take_topup := least(v_prof.topup_credits, v_rem);
    v_prof.topup_credits := v_prof.topup_credits - v_take_topup;
    v_rem := v_rem - v_take_topup;
  end if;

  update public.profiles
  set daily_free_credits = v_prof.daily_free_credits,
      daily_reset_at = v_prof.daily_reset_at,
      monthly_pro_credits = v_prof.monthly_pro_credits,
      rollover_pro_credits = v_prof.rollover_pro_credits,
      topup_credits = v_prof.topup_credits,
      updated_at = now()
  where id = p_user_id;

  insert into public.credit_ledger (user_id, idempotency_key, delta, reason, bucket_breakdown)
  values (
    p_user_id,
    p_idempotency_key,
    -p_cost,
    coalesce(nullif(trim(p_reason), ''), 'studio_export'),
    jsonb_build_object(
      'daily_free', v_take_daily,
      'monthly_pro', v_take_monthly,
      'rollover_pro', v_take_rollover,
      'topup', v_take_topup
    )
  );

  return jsonb_build_object(
    'ok', true,
    'idempotent_replay', false,
    'wallet', jsonb_build_object(
      'plan', v_prof.plan,
      'dailyFree', v_prof.daily_free_credits,
      'monthlyPro', v_prof.monthly_pro_credits,
      'rolloverPro', v_prof.rollover_pro_credits,
      'topup', v_prof.topup_credits
    )
  );
end;
$$;
