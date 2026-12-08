-- Maps the subset of the Windower API used by SmartSkillup onto Ashita v4.
-- Calls marked UNVERIFIED use Ashita names not yet confirmed against the SDK annotations.

local shim = {}

local timers = {}
local self_command_handler = nil
local unmapped_events = {}

local function now()
    return os.clock()
end

local function log(msg)
    print('[SmartSkillup] ' .. tostring(msg))
end

-- Windower-style 'input /ma "Cure" <me>' -> Ashita chat command '/ma "Cure" <me>'
local function send_command(cmd)
    if type(cmd) ~= 'string' or cmd == '' then return end

    local delay, rest = cmd:match('^wait%s+([%d%.]+);%s*(.+)$')
    if delay then
        table.insert(timers, { at = now() + tonumber(delay), cmd = rest })
        return
    end

    local input = cmd:match('^input%s+(.+)$')
    if input then
        if input:sub(1, 1) ~= '/' then input = '/' .. input end
        AshitaCore:GetChatManager():QueueCommand(1, input)
        return
    end

    if cmd:match('^sms%s') or cmd:match('^skillup%s') then
        if self_command_handler then self_command_handler(cmd) end
        return
    end

    log('Unsupported command in shim: ' .. cmd)
end

-- d3d_present is the frame tick, so delayed commands run on the main thread.
local function tick()
    if #timers == 0 then return end
    local t = now()
    for i = #timers, 1, -1 do
        if timers[i].at <= t then
            local cmd = timers[i].cmd
            table.remove(timers, i)
            send_command(cmd)
        end
    end
end

-- Windower spawn_type values used by the loop: 16 = monster, 14 = trust.
-- A trust is an NPC with a non-zero owner (TrustOwnerTargetIndex), per the Ashita SDK.
local function spawn_type_from_entity(ent)
    if bit.band(ent.SpawnFlags or 0, 0x10) ~= 0 then return 16; end
    if (ent.TrustOwnerTargetIndex or 0) ~= 0 then return 14; end
    return 0;
end

local function entity_to_mob(index)
    if not index or index == 0 then return nil end
    local ent = GetEntity(index)
    if not ent or ent.Name == nil or ent.Name == '' then return nil end
    return {
        id = ent.ServerId,
        index = index,
        name = ent.Name,
        hpp = ent.HPPercent,
        distance = ent.Distance,
        spawn_type = spawn_type_from_entity(ent),
        -- Ashita only exposes ClaimStatus, not the claimer's id, so this is "claimed by anyone".
        claimed = (ent.ClaimStatus or 0) ~= 0,
    }
end

local function get_player()
    local mm = AshitaCore:GetMemoryManager()
    local player = mm:GetPlayer()
    local party = mm:GetParty()
    if not player or not party then return nil end

    local res = AshitaCore:GetResourceManager()
    local main_job = player:GetMainJob()
    local sub_job = player:GetSubJob()
    return {
        name = party:GetMemberName(0),
        id = party:GetMemberServerId(0),
        hp = party:GetMemberHP(0),
        mp = party:GetMemberMP(0),
        hpp = party:GetMemberHPPercent(0),
        mpp = party:GetMemberMPPercent(0),
        tp = party:GetMemberTP(0),
        main_job_id = main_job,
        main_job = res:GetString('jobs.names_abbr', main_job),
        main_job_level = player:GetMainJobLevel(),
        sub_job_id = sub_job,
        sub_job = res:GetString('jobs.names_abbr', sub_job),
        sub_job_level = player:GetSubJobLevel(),
    }
end

-- Known spells keyed by spell id, like Windower's get_spells(). Uses IPlayer:HasSpell (SDK-verified).
local function get_spells()
    local player = AshitaCore:GetMemoryManager():GetPlayer()
    local out = {}
    if not player then return out end
    for id = 0, 1023 do
        if player:HasSpell(id) then out[id] = true end
    end
    return out
end

local function get_spell_recasts()
    local mm = AshitaCore:GetMemoryManager()
    local recast = mm.GetRecast and mm:GetRecast() or nil
    local out = {}
    if not recast then return out end
    for id = 0, 1023 do
        local timer = recast:GetSpellTimer(id)
        if timer and timer > 0 then out[id] = timer end
    end
    return out
end

local function get_ability_recasts()
    local player = AshitaCore:GetMemoryManager():GetPlayer()
    local out = {}
    if not player then return out end
    -- Ashita indexes by timer slot; Windower indexes by recast_id. Map before use.
    for index = 0, 31 do
        out[index] = player:GetAbilityRecast(index)
    end
    return out
end

-- Active buff ids. IPlayer:GetBuffs() returns an int16 array; empty slots hold -1.
local function get_buffs()
    local player = AshitaCore:GetMemoryManager():GetPlayer()
    local out = {}
    if not player then return out end
    local buffs = player:GetBuffs()
    -- GetBuffs() is 1-based from Lua: slot 0 is nil, slots 1-32 hold buff ids, empty slots are -1.
    for i = 1, 32 do
        local id = buffs[i]
        if id and id > 0 then out[#out + 1] = id end
    end
    return out
end

-- Assigned BLU spells, read the same way as the blusets addon. Pattern and pointer layout come from blusets' bluemage.lua.
-- UNVERIFIED v4 names: ashita.memory.find, AshitaCore:GetPointerManager():Get. Check against the SDK annotations.
local blu_set_base = nil
local function get_blu_set_base()
    if blu_set_base == nil then
        local pointer = ashita.memory.find('FFXiMain.dll', 0, 'C1E1032BC8B0018D????????????B9????????F3A55F5E5B', 10, 0)
        if pointer == 0 then return nil end
        local offset = ashita.memory.read_uint32(pointer)
        if offset == 0 then return nil end
        blu_set_base = offset
    end
    return blu_set_base
end

-- Matches Windower's get_mjob_data().spells: spell ids of the set BLU spells, empty slots omitted.
local BLU_JOB_ID = 16
local function get_mjob_data()
    local out = { spells = {} }
    local base = get_blu_set_base()
    local player = AshitaCore:GetMemoryManager():GetPlayer()
    if not base or not player then return out end

    -- The sub-job BLU set lives at a different offset.
    local offset = player:GetSubJob() == BLU_JOB_ID and 0xA0 or 0x04
    local inventory = ashita.memory.read_uint32(AshitaCore:GetPointerManager():Get('inventory'))
    if inventory == 0 then return out end
    inventory = ashita.memory.read_uint32(inventory)
    if inventory == 0 then return out end

    local slots = ashita.memory.read_array((inventory + base) + offset, 0x14)
    for i = 1, 0x14 do
        local value = slots and slots[i]
        if value and value ~= 0 then
            out.spells[#out.spells + 1] = value + 512 -- blue magic spell ids start at 512
        end
    end
    return out
end

-- Player status code (0 idle, 1 engaged, 33 resting), matching Windower's get_player().status.
local function get_status()
    local player = GetPlayerEntity()
    return player and player.Status or 0
end

local function get_mob_by_target(target)
    if target == 't' then
        local index = AshitaCore:GetMemoryManager():GetTarget():GetTargetIndex(0)
        return entity_to_mob(index)
    end
    -- Battle target: the sub-target when one is active, otherwise the target (matches Windower's 'bt').
    if target == 'pet' then
        local player = GetPlayerEntity();
        if not player or player.PetTargetIndex == 0 then return nil; end
        return entity_to_mob(player.PetTargetIndex);
    end
    if target == 'bt' then
        local t = AshitaCore:GetMemoryManager():GetTarget()
        local index = t:GetIsSubTargetActive() ~= 0 and t:GetTargetIndex(1) or t:GetTargetIndex(0)
        return entity_to_mob(index)
    end
    local slot = target and target:match('^p(%d)$')
    if slot then
        local party = AshitaCore:GetMemoryManager():GetParty()
        return party and entity_to_mob(party:GetMemberTargetIndex(tonumber(slot))) or nil
    end
    return nil
end

local function get_info()
    local party = AshitaCore:GetMemoryManager():GetParty()
    local zone = party and party:GetMemberZone(0) or nil
    local zone_name = zone and AshitaCore:GetResourceManager():GetString('zones.names', zone) or nil
    return { zone = zone, zone_name = zone_name }
end

-- Shaped like Windower's get_party(): party1/2/3_count, party1_leader, and p0..p5 slots with a mob.
-- Counts and leader come from IParty alliance getters (SDK-verified); slot mobs use the member's target index.
local function get_party()
    local party = AshitaCore:GetMemoryManager():GetParty()
    local out = {}
    if not party then return out end
    out.party1_count = party:GetAlliancePartyMemberCount1()
    out.party2_count = party:GetAlliancePartyMemberCount2()
    out.party3_count = party:GetAlliancePartyMemberCount3()
    out.party1_leader = party:GetAlliancePartyLeaderServerId1()
    for i = 0, 5 do
        if party:GetMemberIsActive(i) == 1 then
            out['p' .. i] = {
                name = party:GetMemberName(i),
                id = party:GetMemberServerId(i),
                mob = entity_to_mob(party:GetMemberTargetIndex(i)),
            }
        end
    end
    return out
end

-- Bag contents keyed like Windower's get_items(). UNVERIFIED: enabled_* flags are always true,
-- since Ashita has no equivalent of Windower's per-bag enable toggle.
local bag_keys = { [0] = 'inventory', [5] = 'satchel', [6] = 'sack', [7] = 'case' }

local function get_items()
    local inv = AshitaCore:GetMemoryManager():GetInventory()
    local out = {}
    if not inv then return out end
    for container, key in pairs(bag_keys) do
        local bag = {}
        for slot = 1, inv:GetContainerCountMax(container) do
            local item = inv:GetContainerItem(container, slot)
            if item and item.Id ~= 0 and item.Count ~= 0 then
                bag[slot] = { id = item.Id, count = item.Count }
            end
        end
        out[key] = bag
        out['enabled_' .. key] = true
    end
    out.max_inventory = inv:GetContainerCountMax(0)
    out.count_inventory = 0
    for _ in pairs(out.inventory) do out.count_inventory = out.count_inventory + 1 end
    return out
end

-- Windower's get_item(bag, slot, count): moves an item into the inventory with the 0x029 item-move packet.
-- Layout copied from the autobox addon (it moves items the same way before /item). Pending in-game confirmation.
local function get_item(bag, slot, count)
    local packet = { 0x29, 0x06, 0, 0, count or 1, 0, 0, 0, bag, 0, slot, 0xFF };
    AshitaCore:GetPacketManager():AddOutgoingPacket(0x29, packet);
end

local event_map = {
    ['outgoing chunk'] = 'packet_out',
    ['incoming chunk'] = 'packet_in',
    ['addon command'] = 'command',
}

local function register_event(...)
    local args = { ... }
    local fn = args[#args]
    for i = 1, #args - 1 do
        local name = args[i]
        local ash = event_map[name]
        if ash then
            ashita.events.register(ash, 'smartskillup_' .. ash, function(e)
                if ash == 'command' then
                    fn(e.command)
                elseif ash == 'packet_in' or ash == 'packet_out' then
                    fn(e.id, e.data)
                end
            end)
        elseif not unmapped_events[name] then
            unmapped_events[name] = true
            log('Event not yet mapped in shim: ' .. name)
        end
    end
end

function shim.install()
    windower = windower or {}
    windower.send_command = send_command
    windower.add_to_chat = function(_, msg) print(tostring(msg)) end
    windower.convert_auto_trans = function(s) return s end
    windower.register_event = register_event
    windower.ffxi = {
        get_player = get_player,
        get_party = get_party,
        get_items = get_items,
        get_item = get_item,
        get_info = get_info,
        get_spells = get_spells,
        get_spell_recasts = get_spell_recasts,
        get_ability_recasts = get_ability_recasts,
        get_buffs = get_buffs,
        get_mjob_data = get_mjob_data,
        get_status = get_status,
        get_mob_by_index = entity_to_mob,
        get_mob_by_target = get_mob_by_target,
    }
    ashita.events.register('d3d_present', 'smartskillup_tick', tick)
end

function shim.set_self_command_handler(fn)
    self_command_handler = fn
end

-- UNVERIFIED: ashita.events.unregister
function shim.uninstall()
    timers = {}
    ashita.events.unregister('d3d_present', 'smartskillup_tick')
end

return shim
