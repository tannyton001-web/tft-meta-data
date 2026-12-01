-- TFT Brain v2 Tier-2 Dynamic Strategy Engine (`brain_logic.lua`, v6.0.0)
-- Executed inside hardened Lua 5.4.7 C99 sandbox (`LuaBrainVM`: 4 MiB heap cap,
-- 50k instruction / 15 ms watchdog, text-only loader, 3-strike circuit breaker).
--
-- Design invariants:
-- 1. Pure deterministic Lua (base, table, string, math, utf8 only; zero I/O or OS).
-- 2. Shadow Parity: on clean v6.0.0 BrainCore baselines, rules emit zero unintended
--    divergence while actively guarding all 7 Tier-2 strategic surfaces and enabling
--    instant Track-A OTA hot-fixes via `M.config` and `M.rules` without IPA rebuilds.

local M = {
  api_version = 1,
  script_version = "6.0.0",
}

-- ===========================================================================
-- Hot-Editable OTA Configuration (`M.config`)
-- ===========================================================================
M.config = {
  -- Surface 1: Macro & Cap-Out
  capout_lv10_min_level = 9,
  reroll_3star_min_push_level = 8,

  -- Surface 2: Comp EV & Anti-Ping-Pong
  forbid_low_reroll_pivot_min_level = 7,
  forbid_low_reroll_min_copies_override = 6,
  stage4_carry_lock_min_stage = 4,
  stage4_carry_lock_min_items = 2,
  stage4_carry_lock_min_copies = 5,

  -- Surface 3: Econ Guardrails
  lv9_donkey_roll_min_pairs = 2,
  lv9_donkey_roll_panic_hp = 28.0,
  early_xp_gold_floor = 20.0,
  stage5_bleed_hp = 50.0,
  stage5_bleed_min_gold = 36.0,
  stage5_bleed_roll_floor = 20,
  stage5_bleed_max_rolls = 3,
  reroll_3star_push_min_gold = 24.0,

  -- Surface 4: Carry Item Protection & ItemRemover Rescue
  -- Exact Set 18 pure tank base items (note: DA_RedBuff is Bow+Bow carry item!)
  pure_tank_items = {
    DA_WarmogsArmor = true,
    DA_SunfireCape = true,
    DA_GargoyleStoneplate = true,
    DA_BrambleVest = true,
    DA_DragonsClaw = true,
    DA_SteadfastHeart = true,
    DA_ProtectorsVow = true,
    DA_Evenshroud = true,
  },
  desperation_stage = 6,
  desperation_hp = 15.0,

  -- Surface 5: Offer Guardrails (configurable OTA blacklist / score boosts)
  offer_blacklist = {
    DA_HardBargain = true,
    DA_18_HardBargain = true,
  },
  offer_boosts = {},

  -- Surface 6: P2 Shop & Bench Protection
  protect_5cost_min_stage = 4,
  protect_5cost_max_bench_used = 6,
  enable_open_slot_5cost_force = true,
  force_buy_da_ids = {},
  forbid_buy_da_ids = {},
  force_lock_da_ids = {},

  -- Super-Linear Progressive Brain (`C2`/`C3`/`C4`) & Lethal / Anti-Scout (`B2`/`B4`)
  scar_activation_threshold = 0.45,
  scar_greed_tempo_trigger = 0.25,
  scar_lv8_stall_min_gold = 34.0,
  lethal_ttl_threshold = 1.5,
  ekf_underdog_bias_threshold = -0.25,
  enable_anti_scout_top3 = true,
  anti_scout_min_time_left = 1.80,
  anti_scout_max_time_left = 3.05,
}

-- ===========================================================================
-- Loop 3 (`C5`) Pure-Data Learned Rules Table (5-Gate `G-Lua-1..5` Verified)
-- ===========================================================================
M.learned_rules = {
  comp_score_deltas = {},
  augment_score_deltas = {},
  synergy_trios = {},
}

-- ===========================================================================
-- Internal Pure-Lua Helpers
-- ===========================================================================
local function str_lower(s)
  if type(s) ~= "string" then
    return ""
  end
  return string.lower(s)
end

local function is_tank_or_fighter_role(role)
  local r = str_lower(role)
  if r == "" then
    return false
  end
  return (string.find(r, "tank", 1, true) ~= nil)
    or (string.find(r, "fighter", 1, true) ~= nil)
    or (string.find(r, "bruiser", 1, true) ~= nil)
end

local function is_emblem_item(item_id)
  if type(item_id) ~= "string" or item_id == "" then
    return false
  end
  return string.find(string.lower(item_id), "emblem", 1, true) ~= nil
end

local function extract_emblem_trait_token(item_id)
  local s = str_lower(item_id)
  local pos = string.find(s, "emblem", 1, true)
  if not pos then
    return ""
  end
  -- Supports both `DA_TraitEmblem` / `DA_Emblem_Trait` / `DA_18_TraitEmblemItem`
  local before = string.sub(s, 1, pos - 1)
  local after = string.sub(s, pos + 6)
  local token = after
  token = string.gsub(token, "^[_]+", "")
  token = string.gsub(token, "item$", "")
  token = string.gsub(token, "augment$", "")
  token = string.gsub(token, "18", "")
  token = string.gsub(token, "[_]+", "")
  if token ~= "" then
    return token
  end
  before = string.gsub(before, "^da_", "")
  before = string.gsub(before, "^tft%d*_", "")
  before = string.gsub(before, "^item_", "")
  before = string.gsub(before, "18_", "")
  before = string.gsub(before, "[_]+", "")
  return before
end

local function is_dead_off_trait_emblem(item_id, ctx)
  if not is_emblem_item(item_id) then
    return false
  end
  local tok = extract_emblem_trait_token(item_id)
  if tok == "" then
    return false
  end
  local comp_traits = ctx.comp_traits
  if type(comp_traits) == "table" and #comp_traits > 0 then
    for i = 1, #comp_traits do
      local ct = string.gsub(str_lower(comp_traits[i]), "[_]+", "")
      if string.find(ct, tok, 1, true) ~= nil then
        return false
      end
    end
    return true
  end
  -- Fallback when comp_traits is empty: check active_traits
  local active = ctx.active_traits
  if type(active) == "table" then
    for tid, cnt in pairs(active) do
      if type(cnt) == "number" and cnt > 0 then
        local norm = string.gsub(str_lower(tid), "[_]+", "")
        if string.find(norm, tok, 1, true) ~= nil then
          return false
        end
      end
    end
  end
  return true
end

local function strip_radiant_item_id(item_id)
  if type(item_id) ~= "string" then
    return ""
  end
  local s = item_id
  s = string.gsub(s, "Radiant$", "")
  s = string.gsub(s, "_Radiant$", "")
  s = string.gsub(s, "^DA_Radiant_", "DA_")
  return s
end

local function is_pure_tank_item(item_id)
  if type(item_id) ~= "string" or item_id == "" then
    return false
  end
  if M.config.pure_tank_items[item_id] then
    return true
  end
  local base_id = strip_radiant_item_id(item_id)
  if base_id ~= item_id and M.config.pure_tank_items[base_id] then
    return true
  end
  return false
end

local function is_component_or_consumable(item_id)
  local s = str_lower(item_id)
  return (string.find(s, "component", 1, true) ~= nil)
    or (string.find(s, "consumable", 1, true) ~= nil)
    or (string.find(s, "remover", 1, true) ~= nil)
    or (string.find(s, "reforger", 1, true) ~= nil)
    or (string.find(s, "duplicator", 1, true) ~= nil)
end

local function find_primary_carry_on_board(ctx)
  local cid = ctx.primary_carry_id
  if type(cid) ~= "string" or cid == "" then
    return nil
  end
  local units = ctx.board_units
  if type(units) ~= "table" then
    return nil
  end
  local best = nil
  for i = 1, #units do
    local u = units[i]
    if u and u.da_id == cid then
      if best == nil or (u.star or 1) > (best.star or 1) then
        best = u
      end
    end
  end
  return best
end

local function has_any_other_unit_with_item_slot(ctx, exclude_index)
  local units = ctx.board_units
  if type(units) ~= "table" then
    return false
  end
  for i = 1, #units do
    local u = units[i]
    if u and u.index ~= exclude_index then
      local items = u.items
      if type(items) ~= "table" or #items < 3 then
        return true
      end
    end
  end
  return false
end

local function find_candidate_by_id(ctx, variant_id)
  if type(variant_id) ~= "string" or variant_id == "" then
    return nil
  end
  local cands = ctx.comp_candidates
  if type(cands) ~= "table" then
    return nil
  end
  for i = 1, #cands do
    local c = cands[i]
    if c and c.variant_id == variant_id then
      return c
    end
  end
  return nil
end

local function is_low_reroll_style(style_str, roll_level)
  local s = str_lower(style_str)
  if string.find(s, "lv5_reroll", 1, true) ~= nil
    or string.find(s, "lv6_reroll", 1, true) ~= nil
    or string.find(s, "slow roll 5", 1, true) ~= nil
    or string.find(s, "slow roll 6", 1, true) ~= nil
  then
    return true
  end
  if type(roll_level) == "number" and roll_level > 0 and roll_level <= 6
    and string.find(s, "reroll", 1, true) ~= nil
  then
    return true
  end
  return false
end

-- ===========================================================================
-- Tier-2 Strategic Rule Modules (`M.rules`) — All 7 Surfaces
-- ===========================================================================
M.rules = {}

-- Surface 1: Macro mode & effective level cap
function M.rules.macro(ctx, base, out)
  local max_lvl = ctx.user_max_level or 10
  local base_cap = base.eff_level_cap or 8

  -- Lv9 -> Lv10 cap unlock when user permits Lv10 and core is stabilized
  if (ctx.level or 1) >= M.config.capout_lv10_min_level
    and max_lvl >= 10
    and (ctx.primary_carry_star or 1) >= 2
    and (ctx.main_tank_star or 1) >= 2
    and base_cap < 10
  then
    out.eff_level_cap = 10
  end

  -- Reroll 3* carry graduation: immediately unlock Lv8/Lv9 push cap
  if ctx.is_reroll_comp
    and (ctx.primary_carry_star or 1) >= 3
    and (ctx.level or 1) < max_lvl
  then
    local target_cap = math.min(max_lvl, math.max(base_cap, (ctx.level or 1) + 1, M.config.reroll_3star_min_push_level))
    if target_cap > (out.eff_level_cap or base_cap) then
      out.eff_level_cap = target_cap
    end
  end

  -- Lethal-clock emergency macro switch (`turns_to_lethal <= 1.5` at Stage 4+ -> Top4Survival)
  if (ctx.stage or 1) >= 4
    and type(ctx.turns_to_lethal) == "number"
    and ctx.turns_to_lethal <= M.config.lethal_ttl_threshold
    and (base.macro_mode or 0) ~= 3
  then
    out.macro_mode = 3
  end

  -- Episodic Scar #4 (`scar_lv8_roll_stall_lost_top1`): unlock Lv9 cap once Lv8 core is 2*
  if (ctx.scar_lv8_roll_stall_lost_top1 or 0.0) >= M.config.scar_activation_threshold
    and (ctx.level or 1) == 8
    and max_lvl >= 9
    and (ctx.primary_carry_star or 1) >= 2
    and (ctx.main_tank_star or 1) >= 2
    and (out.eff_level_cap or base_cap) < 9
  then
    out.eff_level_cap = 9
  end
end

-- Surface 2: Comp EV anti-blind-pivot & Stage 4+ carry lock
function M.rules.comp_ev(ctx, base, out)
  local base_ce = base.comp_ev or {}
  local top_id = base_ce.top_comp_id or ""
  local hud_locked = ctx.hud_locked_comp_id or ""
  local cur_locked = ctx.current_locked_comp_id or ""
  local incumbent = (cur_locked ~= "" and cur_locked) or (ctx.last_top_comp_id or "")

  local ce_out = nil
  local function ensure_ce()
    if ce_out == nil then
      ce_out = {}
      out.comp_ev = ce_out
    end
    return ce_out
  end

  -- Guard 2(a): Block reverse pivot INTO lv5_reroll / lv6_reroll when level >= 7
  if hud_locked == "" and (ctx.level or 1) >= M.config.forbid_low_reroll_pivot_min_level and top_id ~= "" then
    local top_cand = find_candidate_by_id(ctx, top_id)
    if top_cand and is_low_reroll_style(top_cand.levelling_style, top_cand.roll_level) then
      local carry_copies = 0
      if type(ctx.owned_copies) == "table" and top_cand.primary_carry then
        carry_copies = ctx.owned_copies[top_cand.primary_carry] or 0
      end
      if top_id ~= cur_locked and carry_copies < M.config.forbid_low_reroll_min_copies_override then
        local ce = ensure_ce()
        ce.forbid_switch = true
        ce.score_deltas = ce.score_deltas or {}
        ce.score_deltas[top_id] = -0.50
        if incumbent ~= "" and incumbent ~= top_id then
          ce.top_comp_id = incumbent
        end
      end
    end
  end

  -- Guard 2(b): Stage 4+ incumbent lock when primary carry is >=2* with >=2 valid items (or >=5 copies)
  if hud_locked == ""
    and (ctx.stage or 1) >= M.config.stage4_carry_lock_min_stage
    and cur_locked ~= ""
    and top_id ~= ""
    and top_id ~= cur_locked
    and not base_ce.forbid_switch
  then
    local carry = find_primary_carry_on_board(ctx)
    local valid_carry_items = 0
    if carry and type(carry.items) == "table" then
      local is_tf = is_tank_or_fighter_role(carry.role)
      for i = 1, #carry.items do
        local it = carry.items[i]
        if not is_component_or_consumable(it)
          and not is_dead_off_trait_emblem(it, ctx)
          and (is_tf or not is_pure_tank_item(it))
        then
          valid_carry_items = valid_carry_items + 1
        end
      end
    end
    local carry_copies = 0
    if type(ctx.owned_copies) == "table" and ctx.primary_carry_id and ctx.primary_carry_id ~= "" then
      carry_copies = ctx.owned_copies[ctx.primary_carry_id] or 0
    end
    if ((ctx.primary_carry_star or 1) >= 2 and valid_carry_items >= M.config.stage4_carry_lock_min_items)
      or carry_copies >= M.config.stage4_carry_lock_min_copies
    then
      local ce = ensure_ce()
      ce.forbid_switch = true
      ce.locked_comp_id = cur_locked
      ce.top_comp_id = cur_locked
    end
  end

  -- Guard 2(c): Display percentage bounds sanity check
  if type(base_ce.display_pct) == "number" and (base_ce.display_pct < 1 or base_ce.display_pct > 99) then
    local ce = ensure_ce()
    ce.display_pct = math.max(1, math.min(99, math.floor(base_ce.display_pct)))
  end

  -- Guard 2(d): Loop-2 Empirical Bayes comp deltas + Loop-3 `M.learned_rules.comp_score_deltas` + Scar #2
  if hud_locked == "" then
    local function add_delta(vid, dv)
      if type(vid) == "string" and vid ~= "" and type(dv) == "number" and dv ~= 0.0 then
        local ce = ensure_ce()
        ce.score_deltas = ce.score_deltas or {}
        local cur = ce.score_deltas[vid] or 0.0
        ce.score_deltas[vid] = math.max(-0.60, math.min(0.60, cur + dv))
      end
    end
    if type(ctx.comp_eb_deltas) == "table" then
      for vid, dv in pairs(ctx.comp_eb_deltas) do
        if type(dv) == "number" and math.abs(dv) >= 0.005 then
          add_delta(vid, dv)
        end
      end
    end
    if type(M.learned_rules) == "table" and type(M.learned_rules.comp_score_deltas) == "table" then
      for vid, dv in pairs(M.learned_rules.comp_score_deltas) do
        if type(dv) == "number" and math.abs(dv) >= 0.005 then
          add_delta(vid, dv)
        end
      end
    end
    if (ctx.scar_contested_3star_trap or 0.0) >= M.config.scar_activation_threshold
      and ctx.is_reroll_comp
      and ctx.contested_primary
      and top_id ~= ""
    then
      add_delta(top_id, -0.12)
    end
  end
end

-- Surface 3: Economy guardrails (Lv9 zero-pair donkey roll, Stage<4 XP floor, Stage 5+ bleed unfreeze, reroll 3* push)
function M.rules.econ(ctx, base, out)
  if ctx.manual_active or ctx.is_pve_round then
    return
  end
  local be = base.econ or {}
  local action = be.action or "SAVE"
  local reason = be.reason_key or ""
  local gold = ctx.gold or 0.0
  local hp = ctx.hp or 100.0
  local level = ctx.level or 1
  local max_lvl = ctx.user_max_level or 10

  -- Guard 3(a): Block zero-pair donkey-rolling at Lv9 when user allows Lv10
  if level == 9
    and max_lvl >= 10
    and action == "ROLL"
    and (ctx.pair_count or 0) < M.config.lv9_donkey_roll_min_pairs
    and hp > M.config.lv9_donkey_roll_panic_hp
  then
    local push_xp = ctx.allow_level and gold >= 34.0
    out.econ = {
      action = push_xp and "LEVEL" or "SAVE",
      max_rolls = 0,
      max_xp_clicks = push_xp and 1 or 0,
      roll_gold_floor = math.max(be.roll_gold_floor or 30, 30),
      reason_key = "lua_block_lv9_zero_pair_roll",
    }
    return
  end

  -- Guard 3(b): Reroll 3* carry graduation immediate XP push instead of wasting gold rolling
  if ctx.is_reroll_comp
    and (ctx.primary_carry_star or 1) >= 3
    and level < max_lvl
    and ctx.allow_level
    and action == "ROLL"
    and gold >= M.config.reroll_3star_push_min_gold
  then
    out.econ = {
      action = "LEVEL",
      max_rolls = 0,
      max_xp_clicks = 1,
      xp_reserve_gold = 4.0,
      reason_key = "lua_reroll_3star_push_xp",
    }
    return
  end

  -- Guard 3(c): Stage < 4 marginal multi-click XP bankruptcy guard (keep >= 20g post-XP)
  if (ctx.stage or 1) < 4
    and action == "LEVEL"
    and reason == "marginal_level_ev_positive"
    and (be.max_xp_clicks or 0) > 1
  then
    local safe_clicks = math.floor((gold - M.config.early_xp_gold_floor) / 4.0)
    if safe_clicks < (be.max_xp_clicks or 0) then
      if safe_clicks <= 0 then
        out.econ = {
          action = "SAVE",
          max_xp_clicks = 0,
          reason_key = "lua_stage3_xp_20g_floor",
        }
      else
        out.econ = {
          action = "LEVEL",
          max_xp_clicks = safe_clicks,
          reason_key = "lua_stage3_xp_20g_floor",
        }
      end
      return
    end
  end

  -- Guard 3(d): Stage 5+ bleed unfreeze (`clamp_only` freeze with >= 36g & hp <= 50)
  if (ctx.stage or 1) >= 5
    and hp <= M.config.stage5_bleed_hp
    and gold >= M.config.stage5_bleed_min_gold
    and action == "SAVE"
    and string.find(reason, "clamp_only", 1, true) ~= nil
  then
    local core_unupgraded = ((ctx.primary_carry_star or 1) < 2) or ((ctx.main_tank_star or 1) < 2)
    if core_unupgraded and ctx.allow_roll then
      out.econ = {
        action = "ROLL",
        max_rolls = M.config.stage5_bleed_max_rolls,
        roll_gold_floor = M.config.stage5_bleed_roll_floor,
        reason_key = "lua_unfreeze_stage5_bleed_roll",
      }
    elseif level < max_lvl and ctx.allow_level then
      out.econ = {
        action = "LEVEL",
        max_xp_clicks = 1,
        reason_key = "lua_unfreeze_stage5_bleed_xp",
      }
    end
    return
  end

  -- Guard 3(e): Lethal-turn survival unlock (`turns_to_lethal <= 1.5` at Stage 4+)
  if (ctx.stage or 1) >= 4
    and type(ctx.turns_to_lethal) == "number"
    and ctx.turns_to_lethal <= M.config.lethal_ttl_threshold
    and action == "SAVE"
    and gold >= 10.0
    and ctx.allow_roll
    and ((ctx.primary_carry_star or 1) < 2 or (ctx.main_tank_star or 1) < 2 or (ctx.pair_count or 0) >= 1)
  then
    out.econ = {
      action = "ROLL",
      max_rolls = 4,
      roll_gold_floor = 0,
      reason_key = "lua_lethal_ttl_survival_roll",
    }
    return
  end

  -- Guard 3(f): Episodic Scar #1 (`scar_greed_high_tempo`) + Loop-1 Kalman/EKF stabilization
  if ((ctx.stage or 1) == 3 or (ctx.stage or 1) == 4)
    and (ctx.scar_greed_high_tempo or 0.0) >= M.config.scar_activation_threshold
    and ((ctx.kalman_lobby_tempo or 0.0) >= M.config.scar_greed_tempo_trigger
      or (ctx.ekf_combat_bias_b or 0.0) <= M.config.ekf_underdog_bias_threshold)
    and hp <= 60.0
    and gold >= 30.0
    and action == "SAVE"
    and (ctx.primary_carry_star or 1) < 2
    and ctx.allow_roll
  then
    out.econ = {
      action = "ROLL",
      max_rolls = 2,
      roll_gold_floor = 20,
      reason_key = "lua_scar_greed_high_tempo_stabilize",
    }
    return
  end

  -- Guard 3(g): Episodic Scar #4 (`scar_lv8_roll_stall_lost_top1`) — push Lv9 instead of Lv8 donkey-roll
  if level == 8
    and max_lvl >= 9
    and ctx.allow_level
    and (ctx.scar_lv8_roll_stall_lost_top1 or 0.0) >= M.config.scar_activation_threshold
    and action == "ROLL"
    and (ctx.primary_carry_star or 1) >= 2
    and (ctx.main_tank_star or 1) >= 2
    and hp > 32.0
    and gold >= M.config.scar_lv8_stall_min_gold
  then
    out.econ = {
      action = "LEVEL",
      max_rolls = 0,
      max_xp_clicks = 2,
      xp_reserve_gold = 8.0,
      reason_key = "lua_scar_lv8_cap_push_lv9",
    }
    return
  end
end

-- Surface 4: Carry item protection (dead off-trait emblems + pure tank items) & ItemRemover rescue
function M.rules.items(ctx, base, out)
  local carry = find_primary_carry_on_board(ctx)
  local carry_is_tf = carry and is_tank_or_fighter_role(carry.role) or false
  local desperation = ((ctx.stage or 1) >= M.config.desperation_stage)
    and ((ctx.hp or 100.0) <= M.config.desperation_hp)
    and (carry ~= nil)
    and (not has_any_other_unit_with_item_slot(ctx, carry.index))

  local forbid_list = {}
  local forbid_seen = {}
  local function add_forbid(item_id)
    if type(item_id) == "string" and item_id ~= "" and not forbid_seen[item_id] then
      forbid_seen[item_id] = true
      forbid_list[#forbid_list + 1] = item_id
    end
  end

  local function inspect_candidate_item(item_id)
    if type(item_id) ~= "string" or item_id == "" then
      return
    end
    if is_dead_off_trait_emblem(item_id, ctx) then
      add_forbid(item_id)
    elseif (not carry_is_tf) and (not desperation) and is_pure_tank_item(item_id) then
      add_forbid(item_id)
    end
  end

  -- Check both planned carry equips from C++ baseline and current item bench
  local bi = base.items or {}
  if type(bi.planned_carry_items) == "table" then
    for i = 1, #bi.planned_carry_items do
      inspect_candidate_item(bi.planned_carry_items[i])
    end
  end
  if type(ctx.item_bench) == "table" then
    for i = 1, #ctx.item_bench do
      inspect_candidate_item(ctx.item_bench[i])
    end
  end

  local items_out = nil
  local function ensure_items()
    if items_out == nil then
      items_out = {}
      out.items = items_out
    end
    return items_out
  end

  if #forbid_list > 0 then
    ensure_items().forbid_equip_carry_items = forbid_list
  end

  -- Auto-rescue carry holding dead off-trait Emblem or mismatched pure Tank item with ItemRemover
  if ctx.allow_consumables
    and ctx.has_item_remover
    and carry ~= nil
    and (bi.trigger_item_remover_on_unit_idx or -1) < 0
    and type(carry.items) == "table"
    and #carry.items > 0
  then
    local bad_cnt = 0
    local has_dead_emblem = false
    for i = 1, #carry.items do
      local eq = carry.items[i]
      if is_dead_off_trait_emblem(eq, ctx) then
        bad_cnt = bad_cnt + 1
        has_dead_emblem = true
      elseif (not carry_is_tf) and (not desperation) and is_pure_tank_item(eq) then
        bad_cnt = bad_cnt + 1
      end
    end

    local eligible_star = ((carry.star or 1) >= 2) or ((ctx.stage or 1) >= 4 and bad_cnt >= 2)
    if bad_cnt >= 1 and eligible_star then
      local has_bench_replacement = false
      if type(ctx.item_bench) == "table" then
        for i = 1, #ctx.item_bench do
          local bitem = ctx.item_bench[i]
          if not is_component_or_consumable(bitem)
            and not is_dead_off_trait_emblem(bitem, ctx)
            and (carry_is_tf or not is_pure_tank_item(bitem))
          then
            has_bench_replacement = true
            break
          end
        end
      end
      local can_reroute = has_any_other_unit_with_item_slot(ctx, carry.index)
      if has_bench_replacement or can_reroute or #carry.items >= 3 then
        local io_tbl = ensure_items()
        io_tbl.trigger_item_remover_on_unit_idx = carry.index
        io_tbl.remover_reason_key = has_dead_emblem and "lua_rescue_carry_dead_emblem" or "lua_rescue_carry_tank_item"
      end
    end
  end

  -- B4 Reforger rescue: when carry has ONLY a single mismatched item and no ItemRemover is available
  if ctx.allow_consumables
    and (not ctx.has_item_remover)
    and carry ~= nil
    and (bi.trigger_item_remover_on_unit_idx or -1) < 0
    and (items_out == nil or items_out.trigger_item_remover_on_unit_idx == nil)
    and type(carry.items) == "table"
    and #carry.items == 1
  then
    local eq = carry.items[1]
    local is_bad_solo = is_dead_off_trait_emblem(eq, ctx)
      or ((not carry_is_tf) and (not desperation) and is_pure_tank_item(eq))
    if is_bad_solo and type(ctx.item_bench) == "table" then
      for i = 1, #ctx.item_bench do
        if string.find(str_lower(ctx.item_bench[i]), "reforger", 1, true) ~= nil then
          ensure_items().trigger_reforger_on_unit_idx = carry.index
          break
        end
      end
    end
  end

  -- B4 Lethal-turn Combat Wisp buy unlock (`turns_to_lethal <= 1.5` at Stage 4+)
  if (ctx.stage or 1) >= 4
    and type(ctx.turns_to_lethal) == "number"
    and ctx.turns_to_lethal <= M.config.lethal_ttl_threshold
    and ctx.allow_buy
    and type(ctx.shop) == "table"
  then
    local gold = ctx.gold or 0.0
    for i = 1, #ctx.shop do
      local sl = ctx.shop[i]
      if sl and sl.is_wisp and sl.available and (not sl.bought) and gold >= (sl.cost or 0) then
        ensure_items().allow_lethal_wisp_buy = true
        break
      end
    end
  end
end

-- Surface 5: Offer blacklist & OTA boost guard
function M.rules.offers(ctx, base, out)
  local off = ctx.offers
  if type(off) ~= "table" or type(off.offer_ids) ~= "table" or #off.offer_ids == 0 then
    return
  end
  local base_slot = (base.offers and base.offers.chosen_slot) or -1
  local ids = off.offer_ids
  local scores = off.offer_scores or {}

  local learned_augs = (type(M.learned_rules) == "table" and type(M.learned_rules.augment_score_deltas) == "table")
    and M.learned_rules.augment_score_deltas or {}
  local has_boosts = false
  for _ in pairs(M.config.offer_boosts) do
    has_boosts = true
    break
  end
  if not has_boosts then
    for _ in pairs(learned_augs) do
      has_boosts = true
      break
    end
  end

  local base_blacklisted = false
  if base_slot >= 0 and (base_slot + 1) <= #ids then
    local picked_id = ids[base_slot + 1]
    if M.config.offer_blacklist[picked_id] then
      base_blacklisted = true
    end
  end

  if (not base_blacklisted) and (not has_boosts) then
    return
  end

  local best_idx = -1
  local best_score = -1e9
  for i = 1, #ids do
    local oid = ids[i]
    if not M.config.offer_blacklist[oid] then
      local sc = (type(scores[i]) == "number" and scores[i]) or 0.0
      local boost = M.config.offer_boosts[oid]
      if type(boost) == "number" then
        sc = sc + boost
      end
      local lboost = learned_augs[oid]
      if type(lboost) == "number" then
        sc = sc + lboost
      end
      if sc > best_score then
        best_score = sc
        best_idx = i - 1
      end
    end
  end

  if best_idx >= 0 and best_idx ~= base_slot then
    out.offers = { chosen_slot = best_idx }
  end
end

-- Surface 6: P2 Shop buy/forbid/lock masks & 5-cost bench protection
function M.rules.p2_shop(ctx, base, out)
  local ps = nil
  local function ensure_ps()
    if ps == nil then
      ps = {}
      out.p2_shop = ps
    end
    return ps
  end

  -- Guard 6(a): Protect 5-cost bench units from pure-interest selling (`stage >= 4 && bench_used < 7`)
  local protect_mask = 0
  if (ctx.stage or 1) >= M.config.protect_5cost_min_stage
    and (ctx.bench_used or 0) <= M.config.protect_5cost_max_bench_used
    and type(ctx.bench_units) == "table"
  then
    for i = 1, #ctx.bench_units do
      local bu = ctx.bench_units[i]
      if bu and (bu.cost or 0) >= 5 and type(bu.slot) == "number" and bu.slot >= 0 and bu.slot < 9 then
        protect_mask = protect_mask | (1 << bu.slot)
      end
    end
  end
  if protect_mask ~= 0 then
    ensure_ps().protect_bench_slots_mask = protect_mask
  end

  -- Guard 6(b): Configurable OTA force-buy, forbid-buy, force-lock & Lv8+ open-slot 5-cost rescue
  local shop = ctx.shop
  if type(shop) ~= "table" or #shop == 0 then
    return
  end

  local base_buy_mask = (base.p2_shop and base.p2_shop.buy_slots_mask) or 0
  local xp_res = (base.econ and base.econ.xp_reserve_gold) or 0.0
  local gold = ctx.gold or 0.0
  local force_mask = 0
  local forbid_mask = 0
  local want_lock = false
  local open_board_slot = ((ctx.level or 1) >= 8)
    and ((ctx.stage or 1) >= 4)
    and (type(ctx.board_units) == "table" and #ctx.board_units < (ctx.team_size or ctx.level or 1))
    and ((ctx.bench_used or 0) < (ctx.bench_capacity or 9))

  for i = 1, #shop do
    local sl = shop[i]
    if sl and type(sl.slot_idx) == "number" and sl.slot_idx >= 0 and sl.slot_idx < 5 then
      local bit = (1 << sl.slot_idx)
      local da = sl.da_id or ""
      if M.config.forbid_buy_da_ids[da] then
        forbid_mask = forbid_mask | bit
      elseif sl.available and not sl.bought then
        if M.config.force_buy_da_ids[da] and ctx.allow_buy and gold >= (sl.cost or 0) then
          force_mask = force_mask | bit
        elseif M.config.enable_open_slot_5cost_force
          and open_board_slot
          and base_buy_mask == 0
          and ctx.allow_buy
          and (not sl.is_wisp)
          and (sl.cost or 0) >= 5
          and gold >= (sl.cost or 0) + xp_res
        then
          force_mask = force_mask | bit
        end
        if M.config.force_lock_da_ids[da] and gold < (sl.cost or 0) then
          want_lock = true
        end
      end
    end
  end

  if force_mask ~= 0 then
    ensure_ps().force_buy_slots_mask = force_mask
  end
  if forbid_mask ~= 0 then
    ensure_ps().forbid_buy_slots_mask = forbid_mask
  end
  if want_lock and not ctx.shop_locked then
    ensure_ps().force_lock_shop = true
  end
end

-- Surface B2: Top-2/3 Late-Window Anti-Scout Snap Trigger
function M.rules.position(ctx, base, out)
  if not M.config.enable_anti_scout_top3 then
    return
  end
  if (ctx.phase or 0) ~= 5 or (ctx.alive_count or 8) > 3 then
    return
  end
  local tl = ctx.time_left or 99.0
  if tl < M.config.anti_scout_min_time_left or tl > M.config.anti_scout_max_time_left then
    return
  end
  local carry = find_primary_carry_on_board(ctx)
  if not carry or type(carry.slot) ~= "number" or carry.slot < 0 or carry.slot >= 28 then
    return
  end
  local my_col = carry.slot % 7
  if my_col == 3 then
    return
  end
  local opps = ctx.opponents
  if type(opps) ~= "table" then
    return
  end
  for i = 1, #opps do
    local op = opps[i]
    if op and op.is_exact_opponent and type(op.board_units) == "table" then
      for j = 1, #op.board_units do
        local obu = op.board_units[j]
        if obu and type(obu.slot) == "number" and obu.slot >= 0 and obu.slot < 28
          and type(obu.items) == "table" and #obu.items >= 2
        then
          local opp_col = 6 - (obu.slot % 7)
          if (my_col < 3 and opp_col < 3) or (my_col > 3 and opp_col > 3) then
            out.position = { force_anti_scout_snap = true }
            return
          end
        end
      end
    end
  end
end

-- Optional Track-A hot-patched custom rule list: `function(ctx, base, out)`
M.custom_rules = {}

-- ===========================================================================
-- Main Per-Tick Entrypoint (`M.evaluate_tick(ctx, base)`)
-- ===========================================================================
function M.evaluate_tick(ctx, base)
  local out = {}
  M.rules.macro(ctx, base, out)
  M.rules.comp_ev(ctx, base, out)
  M.rules.econ(ctx, base, out)
  M.rules.items(ctx, base, out)
  M.rules.offers(ctx, base, out)
  M.rules.p2_shop(ctx, base, out)
  M.rules.position(ctx, base, out)
  for i = 1, #M.custom_rules do
    local fn = M.custom_rules[i]
    if type(fn) == "function" then
      fn(ctx, base, out)
    end
  end
  return out
end

return M
