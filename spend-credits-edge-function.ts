// Supabase Edge Function: spend-credits-edge-function.ts
// Implements atomic waterfall credit deduction (daily_free -> monthly_pro -> rollover_pro -> topup)
// with idempotency keys via public.spend_credits_waterfall RPC.
//
// Credit Model (aligned with index.html):
//   - 10 daily free credits (resets every 24h, no rollover)
//   - One-time never-expiring packs: 40 / 100 / 250 credits (₹49 / ₹99 / ₹199 or $1.49 / $2.99 / $5.99)
//   - Costs: 1 credit per 300 DPI A4 page/card or Math OCR scan; 2 credits per 600 DPI export;
//            0 credits for typing, rhythm, circuit diagrams, and live preview.

import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};

Deno.serve(async (req: Request) => {
  if (req.method === 'OPTIONS') {
    return new Response('ok', { headers: corsHeaders });
  }
  if (req.method !== 'POST') {
    return new Response(JSON.stringify({ error: 'Method not allowed' }), {
      status: 405,
      headers: { ...corsHeaders, 'Content-Type': 'application/json' },
    });
  }

  try {
    const supabaseUrl = Deno.env.get('SUPABASE_URL') ?? '';
    const serviceRoleKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? '';
    const authHeader = req.headers.get('Authorization') ?? '';

    if (!supabaseUrl || !serviceRoleKey) {
      return new Response(JSON.stringify({ error: 'Server billing configuration missing' }), {
        status: 500,
        headers: { ...corsHeaders, 'Content-Type': 'application/json' },
      });
    }

    const adminClient = createClient(supabaseUrl, serviceRoleKey, {
      auth: { persistSession: false },
    });

    const token = authHeader.replace(/^Bearer\s+/i, '').trim();
    if (!token) {
      return new Response(JSON.stringify({ error: 'Missing Authorization bearer token' }), {
        status: 401,
        headers: { ...corsHeaders, 'Content-Type': 'application/json' },
      });
    }

    const { data: userData, error: userErr } = await adminClient.auth.getUser(token);
    if (userErr || !userData?.user) {
      return new Response(JSON.stringify({ error: 'Unauthorized' }), {
        status: 401,
        headers: { ...corsHeaders, 'Content-Type': 'application/json' },
      });
    }

    const body = await req.json().catch(() => ({}));
    const cost = Math.round(Number(body?.cost ?? 0));
    const reason = String(body?.reason ?? 'studio_export').slice(0, 120);
    const idempotencyKey = String(body?.idempotency_key ?? '').trim().slice(0, 128);

    if (!Number.isFinite(cost) || cost <= 0 || cost > 500) {
      return new Response(JSON.stringify({ error: 'Invalid credit cost' }), {
        status: 400,
        headers: { ...corsHeaders, 'Content-Type': 'application/json' },
      });
    }
    if (!idempotencyKey) {
      return new Response(JSON.stringify({ error: 'Missing idempotency_key' }), {
        status: 400,
        headers: { ...corsHeaders, 'Content-Type': 'application/json' },
      });
    }

    const { data: rpcData, error: rpcErr } = await adminClient.rpc('spend_credits_waterfall', {
      p_user_id: userData.user.id,
      p_cost: cost,
      p_reason: reason,
      p_idempotency_key: idempotencyKey,
    });

    if (rpcErr) {
      return new Response(JSON.stringify({ error: rpcErr.message }), {
        status: 500,
        headers: { ...corsHeaders, 'Content-Type': 'application/json' },
      });
    }

    if (!rpcData?.ok) {
      return new Response(
        JSON.stringify({
          error: `Insufficient credits (need ${rpcData?.required ?? cost}, available ${rpcData?.available ?? 0})`,
          ...rpcData,
        }),
        { status: 402, headers: { ...corsHeaders, 'Content-Type': 'application/json' } }
      );
    }

    return new Response(JSON.stringify(rpcData), {
      status: 200,
      headers: { ...corsHeaders, 'Content-Type': 'application/json' },
    });
  } catch (err) {
    return new Response(JSON.stringify({ error: err instanceof Error ? err.message : 'Internal error' }), {
      status: 500,
      headers: { ...corsHeaders, 'Content-Type': 'application/json' },
    });
  }
});
