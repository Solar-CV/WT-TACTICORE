require ecs
require pathfinder
require %appGame.es.ground_spawn_clearance_common
require DagorMath
require DagorSystem
require DagorConsole
require math
require math.base
require strings
require daslib/strings_boost
require net
require app
require Mission
require Unit
require MPlayer
require Plane
require FlightModelWrap
require WTDamageModel
require IGroundModel
require vehicle
require HeavyVehicleModel
require WarShipModel
require Weapon
require CollisionTraces
require SmokeOccluder
require Dacoll
require dm
require DagorDataBlock
require level
require %appGame.wt_events
require %game.unit.unit_events
require %game.unit.ammo_stowage_events
require %game.dm.fire_system_events
require %game.events
require %game.utils.utils_common
require %game.unit.repair_system_common
require %game.unit.repair_system_events
require %game.unit.extinguish_system_events
require %appGame.es.offline_spawn_placement_common
require %appGame.es.offline_carrier_spawn_common
// Air ES files are discovered independently by the native script loader.
// Player deployment depends only on the read-only inventory utility.
require %appGame.es.offline_air_inventory_common
require %appGame.es.offline_projectile_lookup
require %appGame.es.offline_air_severe_common
require %appGame.es.offline_navigation

// Mission unitSetProperties converts km/h to m/s. The direct MoveSys API does
// not: native ac9040 -> 13a9cb0 stores the argument as m/s. Keep both paths at
// the same requested 70 km/h rather than making direct routes run at 252 km/h.
[es(tag=server, REQUIRE=unit_tag__gm)]
def ordinary_task_speed_model_es(evt : CmdInitComponent; var task_speed__gearing : float2&)
  task_speed__gearing = float2(0.0)
  if evt.modelBlk == null
    return
  let physics = datablock_get_block_by_name(*evt.modelBlk,"VehiclePhys")
  let mechanics = physics != null ? datablock_get_block_by_name(*physics,"mechanics") : null
  let engine = physics != null ? datablock_get_block_by_name(*physics,"engine") : null
  if mechanics == null || engine == null
    return
  let ratios = datablock_get_block_by_name(*mechanics,"gearRatios")
  let reduction = abs(datablock_getReal(*mechanics,"mainGearRatio",0.0)*datablock_getReal(*mechanics,"sideGearRatio",0.0))
  let radius = datablock_getReal(*mechanics,"driveGearRadius",0.0)
  let rpm = datablock_getReal(*engine,"maxRPM",0.0)
  if ratios == null || reduction <= 0.0 || radius <= 0.0 || rpm <= 0.0
    return
  task_speed__gearing = float2(0.0)
  let shaft = rpm*6.2831853/60.0*radius/reduction
  for index in range(ratios.paramCount)
    if datablock_get_param_name(*ratios,uint(index)) != "ratio"
      continue
    let ratio = datablock_getReal(*ratios,index)
    if ratio>0.0
      task_speed__gearing.x = max(task_speed__gearing.x,shaft/ratio)
    elif ratio<0.0
      task_speed__gearing.y = max(task_speed__gearing.y,-shaft/ratio)

def mission_drive_steering_radius(phys : VehiclePhysActor) : float
  let count = int(phys.phys.currentState.wheelCount)
  if count < 2 || count > 64
    return 0.0
  var first = 1.0e8
  var last = -1.0e8
  var steer = 0.0
  for i in range(count)
    let wheel = vehicle_phys_get_wheel(phys.phys,i)
    if wheel == null
      continue
    first = min(first,float(wheel.pos.x))
    last = max(last,float(wheel.pos.x))
    steer = max(steer,abs(wheel.maxSteeringDeflection))
  return steer > 0.01 && steer < 1.56 && last-first > 0.1 ? (last-first)/tan(steer) : 0.0

def mission_drive_cruise(unit : Unit const?; gearing : float; fraction : float) : float
  let model = as_hv(unit)
  let nativeLimit = model != null ? model.getMaxSpeed : 0.0
  let maximum = gearing > 0.0 ? (nativeLimit > 0.0 ? min(gearing,nativeLimit) : gearing) : nativeLimit
  return maximum*fraction

def ordinary_task_corner_speed(unit : Unit const?; destination : float3; cruise : float) : float
  let road = destination-unit.pos
  let actualTurn = dot(normalize(float2(road.x,road.z)), normalize(float2(unit.unitTm[0].x,unit.unitTm[0].z)))
  var radius = 0.0
  if actualTurn < 0.9
    query(unit.eid) <| $ [es] (vehicle_net_phys : VehiclePhysActor)
      radius = mission_drive_steering_radius(vehicle_net_phys)
  // radius == 0 means the chassis has no steered wheels (tracked, or the model
  // exposes none). Feeding max(2.0, radius) into the corner formula then caps
  // every tracked tank at 1.9 m/s whenever it is more than ~26 degrees off the
  // target, which is the crawl seen in the field. Such vehicles pivot, so only
  // the braking limit applies.
  let corner = radius > 0.0 && actualTurn < 0.9 ? sqrt(1.8*max(2.0,radius)) : cruise
  return min(cruise,min(corner,sqrt(2.0*1.8*length(road))))

// 70 km/h with the trace-only native avoidance overshoots the short final legs
// and turns them into stop-and-reverse shuttles; 56 km/h keeps the approach
// fast without the reversal loop.
let TAC_CRUISE_SPEED_KMH = 70.0 * 0.8
let TAC_CRUISE_SPEED_MPS = TAC_CRUISE_SPEED_KMH / 3.6
let WTOFFLINE_VERBOSE_DAMAGE = false

// Fire discipline switch.
//   true  = "fire_at_will": the native aimer engages anything it can see, which
//           is what the r37 lineage runs and why their bots read as aggressive.
//           The barrel gate below is bypassed, because a free-fire aimer picks
//           its own targets and a hold order from us only silences the vehicle.
//   false = "attack_target": only the target this controller registers is
//           engaged, with the 1.5/3 degree barrel gate on top.
let TAC_FIRE_AT_WILL = false

// ---------------------------------------------------------------------------
// Anti-air firing table.
//
// The old controller gave every SPAA a flat 20 km aim/attack order with the
// search radar on, so aircraft died to the first burst on the horizon. The
// catalog carries no weapon data, so the class is derived from the unit name
// (missile families) and the era; each tier below is a hard cap on when an AA
// vehicle is allowed to open fire.
//
// 0 = machine-gun AA, 1 = cannon AA, 2 = radar cannon AA, 3 = missile AA.
// Missile tiers are recognised by family name: the catalog has no weapon data
// and the era alone cannot separate a Gepard from a Roland.
def tac_aa_is_missile(name : string) : bool
  return starts_with(name, "tankModels/ussr_pantsyr") || starts_with(name, "tankModels/germ_iris_slm") || starts_with(name, "tankModels/us_nasams") || starts_with(name, "tankModels/sw_nasams") || starts_with(name, "tankModels/sw_nomads") || starts_with(name, "tankModels/sw_eldenhet") || starts_with(name, "tankModels/sw_crotale") || starts_with(name, "tankModels/fr_crotale") || starts_with(name, "tankModels/sw_asrad") || starts_with(name, "tankModels/il_spyder") || starts_with(name, "tankModels/il_machbet") || starts_with(name, "tankModels/il_mim_72") || starts_with(name, "tankModels/us_sl_amraam") || starts_with(name, "tankModels/us_xm_975_roland") || starts_with(name, "tankModels/us_mim_72") || starts_with(name, "tankModels/us_lav_ad") || starts_with(name, "tankModels/us_adats") || starts_with(name, "tankModels/uk_adats") || starts_with(name, "tankModels/uk_sky_sabre") || starts_with(name, "tankModels/uk_stormer") || starts_with(name, "tankModels/uk_tracked_rapier") || starts_with(name, "tankModels/uk_9a3") || starts_with(name, "tankModels/fr_samp_t") || starts_with(name, "tankModels/fr_vab_santal") || starts_with(name, "tankModels/fr_amx_30_roland") || starts_with(name, "tankModels/it_samp_t") || starts_with(name, "tankModels/it_9a3") || starts_with(name, "tankModels/it_otobreda_sidam_25_mistral") || starts_with(name, "tankModels/germ_flarakrad") || starts_with(name, "tankModels/germ_flarakpz_1") || starts_with(name, "tankModels/germ_9a3") || starts_with(name, "tankModels/ussr_buk_m3") || starts_with(name, "tankModels/ussr_tor_m1") || starts_with(name, "tankModels/ussr_zprk_2s6") || starts_with(name, "tankModels/ussr_9a3") || starts_with(name, "tankModels/cn_hq_11") || starts_with(name, "tankModels/cn_hq_17") || starts_with(name, "tankModels/cn_fk_2000") || starts_with(name, "tankModels/cn_tor_m1") || starts_with(name, "tankModels/cn_antelope") || starts_with(name, "tankModels/jp_type_03_chusam") || starts_with(name, "tankModels/jp_type_81_tansam") || starts_with(name, "tankModels/jp_type_93") || starts_with(name, "tankModels/sw_lvrbv_701")

def tac_aa_class(name : string; era : int) : int
  // Split batteries — a fire-control vehicle plus one or more launcher vehicles
  // spawned as separate units (NASAMS, IRIS-SLM, BUK-M3, SAMP/T, Sky Sabre …) —
  // are their own tier. Their radar aperture and missiles are far larger than a
  // self-propelled field vehicle's, so they get a site radius instead of the
  // field missile radius.
  if ends_with(name, "_launcher") || ends_with(name, "_fcs")
    return 4
  if tac_aa_is_missile(name)
    return 3
  if era >= 2
    return 2
  if era == 1
    return 1
  return 0

// Furthest distance at which this tier may pull the trigger. The first field
// build used 600/800/1200/2600 and the AA almost never fired: aircraft orbit at
// 1.5-4 km and the old table only covered the last few hundred metres. These are
// the same tiers widened by roughly half.
//
// v2.1: the missile tier now follows the era. A modern SPAA (era 2) reaches
// 5.5 km, everything older stays at 3.0 km — a 1970s missile vehicle should not
// be shooting at the same distance as a 2020s one.
def tac_aa_attack_range(aaClass : int; era : int) : float
  // Tier 4 is the static site battery: 15 km covers the map and the ring around
  // it, which is the point of a strategic SAM. Real systems reach 25-120 km;
  // this is already compressed, and the 15 km ceiling is the figure the v2 plan
  // set to stop a large target from stacking multipliers past the map edge.
  if aaClass == 4
    return 15000.0
  if aaClass == 3
    return era >= 2 ? 7000.0 : 3000.0
  return aaClass == 2 ? 1600.0 : aaClass == 1 ? 1200.0 : 900.0

// v2.4 target-type multiplier. A bomber is a large, slow, high-value target and
// is worth opening up on sooner; a helicopter hugs the ground and sits in the
// clutter, so it gets engaged later rather than spraying at it from the maximum
// range. Classified from the unit itself — the engine exposes isHelicopter and
// the bounding box, not an aircraft category.
def tac_aa_target_mul(target : Unit?) : float
  if target == null
    return 1.0
  if target.isHelicopter
    return 0.85
  let box = target.boundingBox
  let span = max(box.boxMax.x - box.boxMin.x, box.boxMax.z - box.boxMin.z)
  if span >= 22.0
    return 1.2
  if span <= 9.0
    return 0.9
  return 1.0

// 0 track only, 1 short burst, 2 long burst, 3 sustained fire.
def tac_aa_mode(aaClass : int; era : int; distance : float; reachMul : float) : int
  let reach = tac_aa_attack_range(aaClass, era) * reachMul
  if distance > reach
    return 0
  // Class 2 (radar cannon) fires in three bands by request: short bursts from
  // 1600 m, long bursts from 1200 m, sustained inside 1000 m. The old 600/1100
  // split kept it holding fire until the aircraft was almost overhead.
  let sustained = aaClass >= 3 ? reach : aaClass == 2 ? 1000.0 : aaClass == 1 ? 400.0 : 300.0
  if distance <= sustained
    return 3
  let longBand = aaClass >= 3 ? reach : aaClass == 2 ? 1200.0 : aaClass == 1 ? 800.0 : 600.0
  return distance <= longBand ? 2 : 1

def tac_aa_burst_time(mode : int) : float
  return mode == 2 ? 1.2 : 0.5

def tac_aa_rest_time(mode : int) : float
  return mode == 2 ? 0.4 : 0.8

// v2: engagement envelope by era. Ground vehicles used the native aimer range,
// which is far beyond what a real crew would engage at; these are the numbers
// from the v2 plan (discover 1600/2400/3200, fire 1200/1800/2400).
def tac_era_mul(era : int) : float
  return era >= 2 ? 2.0 : era == 1 ? 1.5 : 1.0



[es(tag=server, on_event=EventEntityCreated)]
def wtoffline_scout_marker_es(evt : Event; eid : EntityId;
                             wtoffline_scout_marker__targetRaw : int;
                             wtoffline_scout_marker__duration : float)
  query(EntityId(uint(wtoffline_scout_marker__targetRaw))) <| $ [es] (var unit__ref : UnitRef&; unit__missionName : string; team : int)
    if team != 2 || unit__ref.unit == null || !unit__ref.unit.isAlive || unit__ref.unit.isDelayed
      return
    using() <| $(var blk : DataBlock)
      add(blk, "target", unit__missionName)
      add(blk, "set", true)
      add(blk, "ignoreLineOfSight", true)
      add(blk, "indicatorNotVisibleOpacity", 1.0)
      add(blk, "expireDuration", wtoffline_scout_marker__duration)
      add(blk, "blinksCount", 0)
      call_mission_action("unitSetIndication", blk)
  destroyEntity(eid)

def wtoffline_player_actor(name : string) : bool
  // A single plane in an armada is materialized as the native child player_0.
  return name == "player" || name == "player_0"

def wtoffline_bomb_count(unit : Unit const?) : int
  if unit == null || unit.isDelayed
    return 0
  let fmw = as_fmw(unit)
  if fmw == null
    return 0
  return wtoffline_air_group_ammo(unit, WeaponTriggerGroups.TRIGGER_GROUP_BOMBS)

def wtoffline_combat_unit(className : string; name : string; unit : Unit const?; team : int) : bool
  if wtoffline_player_actor(name) || starts_with(name, "ally") || starts_with(name, "enemy")
    return true
  // Native Air RB map ground/airfield targets have their original mission
  // names, not roster aliases. They can take real damage without becoming
  // players on TAB. Strategic base aiming proxies have a separate event path.
  return unit != null && !unit.isDelayed && (team == 1 || team == 2) && !name.empty() && find(className, "dummy") == -1 && find(name, "_bomb_target") == -1

[es(tag=server, on_event=EventFlightStart, REQUIRE=unit_spawn_and_route)]
def unit_spawn_and_route_wake_es(evt : Event;
                                 var unit__ref : UnitRef&;
                                 unit__missionName : string)
  var spawnPointTm = IDENT_TM
  if !get_waypoints_point_tm("{unit__missionName}_waypoints", 0, spawnPointTm)
    return
  *unit__ref.unit |> setDelayed(false)

[es(tag=server, on_event=EventUnitDelayedStatusChanged, REQUIRE=unit_spawn_and_route, after=unit_init_completed_es)]
def unit_spawn_and_route_assign_es(evt : Event;
                                   var unit__ref : UnitRef&;
                                   unit__missionName : string;
                                   active : bool)
  if !active
    return
  let routeName = "{unit__missionName}_waypoints"
  var spawnPointTm = IDENT_TM
  if !get_waypoints_point_tm(routeName, 0, spawnPointTm)
    logerr("unit_spawn_and_route: route '{routeName}' not found for '{unit__missionName}'")
    return
  var spawnHeading = spawnPointTm[0]
  var nextPointTm = IDENT_TM
  if get_waypoints_point_tm(routeName, 1, nextPointTm)
    var directionToNextPoint = nextPointTm[3] - spawnPointTm[3]
    directionToNextPoint.y = 0.
    if length(directionToNextPoint) > 0.01
      spawnHeading = normalize(directionToNextPoint)
  if unit__ref.unit.isShip
    if !unit__ref.unit.isSubmarine
      spawnPointTm[3].y = get_water_level()
  elif unit__ref.unit.isGroundModel
    drop_object_on_ground_normal(spawnPointTm, true, 3000.)
  let up = float3(0., 1., 0.)
  *unit__ref.unit |> teleportToPos(false, spawnPointTm[3])
  unit__ref.unit |> setOrientation(spawnHeading, up)
  using() <| $(var blk : DataBlock)
    add(blk, "object", unit__missionName)
    add(blk, "route", routeName)
    call_mission_action("unitSetRoute", blk)

// Local GUI requests carry a selected, owned crew vehicle only.
// Keep the bridge restricted to the native change-unit/respawn pair.
def ground_spawn_previous_local() : EntityId
  let human = player_get_local()
  let own = human != null ? getOwnedUnit(*human) : null
  if own != null
    return own.eid
  var previous = INVALID_ENTITY_ID
  query() <| $ [es] (eid : EntityId; unit__missionName : string; unit__ref : UnitRef)
    if wtoffline_player_actor(unit__missionName) && unit__ref.unit != null
      previous = eid
  return previous

// Ground mission actors may have been constructed while the deployment screen
// was open. Defer each individual first wake until its actual model fits.
def ground_spawn_queue_first(actor : string) : bool
  if !starts_with(actor,"ally_") && !starts_with(actor,"enemy_")
    return false
  var matched = false
  query() <| $ [es] (eid : EntityId; unit__ref : UnitRef; unit__missionName : string)
    let unit = unit__ref.unit
    if (unit__missionName != actor && unit__missionName != "{actor}_0") || unit == null || !unit.isGroundModel
      return
    matched = true
    if unit.isAlive && unit.isDelayed
      createEntity("wtoffline_ground_first_request") <| $(init)
        init |> set("ground_first__unit",eid)
        init |> set("ground_first__actor",actor)
  return matched

[es(tag=server,no_order)]
def ground_spawn_first_es(act : UpdateStageInfoAct; eid : EntityId; ground_first__unit : EntityId;
    ground_first__actor : string; var ground_spawn__holding : bool&; var ground_spawn__radius : float&;
    var ground_spawn__position : float3&; var ground_spawn__next : float&)
  if act.curTime < ground_spawn__next
    return
  ground_spawn__next = act.curTime+0.25
  let unit = get_unit_by_eid(ground_first__unit)
  if unit == null || !unit.isAlive || !unit.isDelayed
    // Once active, its world hull takes over from the reservation.
    destroyEntity(eid)
    return
  if ground_spawn__holding || unit.isLoading
    return
  ground_spawn__radius = ground_spawn_unit_radius(unit)
  let preferred = "bot_spawn_{ground_first__actor}"
  let side = starts_with(ground_first__actor,"ally_") ? "ally" : "enemy"
  let target = ground_spawn_choose(preferred,side,ground_spawn__radius,eid,ground_first__unit)
  if target.empty()
    return
  ground_spawn__position = get_area_center_by_name(target)
  ground_spawn__holding = true
  // Only the unpublished and still-delayed first life can take this branch.
  let delta = unit.pos-ground_spawn__position
  if target != preferred || delta.x*delta.x+delta.z*delta.z > 1.0
    wtoffline_place_replacement(ground_first__actor,target)
  using() <| $(var action : DataBlock)
    add(action,"target",ground_first__actor)
    call_mission_action("unitWakeUp",action)
  print("WTOFFLINE GROUND_SPAWN first actor={ground_first__actor} preferred={preferred} target={target} radius={ground_spawn__radius}\n")

[es(tag=server, on_appear)]
def wtoffline_start_teams_es(evt : Event; ground_spawn__managed : bool = false;
                            wtoffline_start_teams__grouped : bool;
                            wtoffline_start_teams__airRadarHeight : bool;
                            wtoffline_start_teams__individualCount : int;
                            var wtoffline_start_teams__done : bool&)
  if wtoffline_start_teams__done
    return
  wtoffline_start_teams__done = true
  if wtoffline_start_teams__airRadarHeight
    // Original renderer-owned detection flash, not a repeated mission marker.
    // The existing native collective-detection transition owns when it starts.
    console_command("render.blink_time 1")
  static_if typeinfo has_field<dmgInitiatorType>(type<OffenderData>)
    print("WTOFFLINE native projectile category metadata available\n")
  else
    print("WTOFFLINE native projectile category metadata unavailable\n")
  for index in range(0, wtoffline_start_teams__individualCount > 0 ? wtoffline_start_teams__individualCount : wtoffline_start_teams__grouped ? 3 : 1)
    let ally = wtoffline_start_teams__individualCount > 0 || wtoffline_start_teams__grouped ? "ally_{index}" : "ally"
    let enemy = wtoffline_start_teams__individualCount > 0 || wtoffline_start_teams__grouped ? "enemy_{index}" : "enemy"
    if wtoffline_start_teams__individualCount > 0 && index >= wtoffline_start_teams__individualCount / 2
      continue
    if wtoffline_start_teams__airRadarHeight
      // Only still-delayed first-life armadas. Ground mode spawns and living
      // aircraft are never moved by this AGL initialization.
      query() <| $ [es] (unit__missionName : string; unit__ref : UnitRef)
        if unit__ref.unit == null || !unit__ref.unit.isDelayed || !unit__ref.unit.isAlive
          return
        if unit__missionName == ally || unit__missionName == "{ally}_0"
          wtoffline_place_replacement(unit__missionName, "bot_spawn_{ally}", true)
        elif unit__missionName == enemy || unit__missionName == "{enemy}_0"
          wtoffline_place_replacement(unit__missionName, "bot_spawn_{enemy}", true)
    if wtoffline_start_teams__individualCount == 0 || index < wtoffline_start_teams__individualCount / 2 - 1
      if !ground_spawn__managed || !ground_spawn_queue_first(ally)
        using() <| $(var blk : DataBlock)
          add(blk, "target", ally)
          call_mission_action("unitWakeUp", blk)
    if !ground_spawn__managed || !ground_spawn_queue_first(enemy)
      using() <| $(var blk : DataBlock)
        add(blk, "target", enemy)
        call_mission_action("unitWakeUp", blk)
  if wtoffline_start_teams__airRadarHeight
    using() <| $(var ready : DataBlock)
      add(ready, "var", "offline_teams_released")
      add(ready, "value", true)
      call_mission_action("varSetBool", ready)
  print("WTOFFLINE native teams released after initial deployment\n")

[es(tag=server, on_appear, REQUIRE_NOT=ground_spawn__managed)]
def wtoffline_respawn_request_es(evt : Event;
                               wtoffline_request__unit : string;
                               wtoffline_request__weapon : string;
                               wtoffline_request__kind : string;
                               wtoffline_request__target : string;
                               wtoffline_request__mods : string;
                               wtoffline_request__payload : string;
                               wtoffline_request__bullets0 : string;
                               wtoffline_request__bullets1 : string;
                               wtoffline_request__bullets2 : string;
                               wtoffline_request__bullets3 : string;
                               wtoffline_request__count0 : int;
                               wtoffline_request__count1 : int;
                               wtoffline_request__count2 : int;
                               wtoffline_request__count3 : int;
                               wtoffline_request__initial : bool;
                               var wtoffline_request__previousEid : EntityId&;
                               var wtoffline_request__pending : float&;
                               var wtoffline_request__done : bool&)
  if wtoffline_request__done || wtoffline_request__unit.empty()
    return
  wtoffline_request__done = true
  query() <| $ [es] (eid : EntityId; unit__missionName : string; unit__ref : UnitRef)
    if wtoffline_player_actor(unit__missionName) && unit__ref.unit != null
      wtoffline_request__previousEid = eid
  wtoffline_request__pending = -1.0
  using() <| $(var blk : DataBlock)
    add(blk, "object", "player")
    add(blk, "object_type", wtoffline_request__initial ? "isAlive" : "isKilled")
    add(blk, "target", wtoffline_request__target)
    add(blk, "unit_class", wtoffline_request__unit)
    add(blk, "model", wtoffline_request__unit)
    add(blk, "weaponPreset", wtoffline_request__weapon)
    for modification in split(wtoffline_request__mods, ";")
      if !modification.empty()
        add(blk, "modification", modification)
    add(blk, "applyAllMods", false)
    add(blk, "type", wtoffline_request__kind)
    // The native changeUnit parser defaults every omitted ammo count to zero.
    // As in the original tutorial actions, request a full, capacity-clamped load.
    add(blk, "bullets0", wtoffline_request__bullets0)
    add(blk, "bullets1", wtoffline_request__bullets1)
    add(blk, "bullets2", wtoffline_request__bullets2)
    add(blk, "bullets3", wtoffline_request__bullets3)
    add(blk, "bulletsCount0", wtoffline_request__count0)
    add(blk, "bulletsCount1", wtoffline_request__count1)
    add(blk, "bulletsCount2", wtoffline_request__count2)
    add(blk, "bulletsCount3", wtoffline_request__count3)
    if !wtoffline_request__payload.empty()
      if !datablock_load(blk, wtoffline_request__payload)
        print("WTOFFLINE native spawn payload load failed\n")
        return
    call_mission_action("changeUnit", blk)
  print("WTOFFLINE native replacement loading unit={wtoffline_request__unit} target={wtoffline_request__target}\n")

[es(tag=server, REQUIRE=ground_spawn__managed)]
def ground_spawn_wtoffline_respawn_request_es(act : UpdateStageInfoAct; eid : EntityId; var ground_spawn__holding : bool&; var ground_spawn__radius : float&;
                               var ground_spawn__position : float3&; var ground_spawn__next : float&;
                               wtoffline_request__unit : string;
                               wtoffline_request__weapon : string;
                               wtoffline_request__kind : string;
                               var wtoffline_request__target : das_string&;
                               wtoffline_request__mods : string;
                               wtoffline_request__payload : string;
                               wtoffline_request__bullets0 : string;
                               wtoffline_request__bullets1 : string;
                               wtoffline_request__bullets2 : string;
                               wtoffline_request__bullets3 : string;
                               wtoffline_request__count0 : int;
                               wtoffline_request__count1 : int;
                               wtoffline_request__count2 : int;
                               wtoffline_request__count3 : int;
                               wtoffline_request__initial : bool;
                               var wtoffline_request__previousEid : EntityId&;
                               var wtoffline_request__pending : float&;
                               var wtoffline_request__done : bool&)
  if wtoffline_request__done || wtoffline_request__unit.empty()
    return
  if act.curTime < ground_spawn__next
    return
  wtoffline_request__previousEid = ground_spawn_previous_local()
  if wtoffline_request__kind == "tank"
    var preferred = "{wtoffline_request__target}"
    ground_spawn__radius = ground_spawn_model_radius(wtoffline_request__unit)
    let human = player_get_local()
    let own = human != null ? getOwnedUnit(*human) : null
    let skip = wtoffline_request__initial && own != null && own.eid == wtoffline_request__previousEid ? own.eid : INVALID_ENTITY_ID
    let target = ground_spawn_choose(preferred,"ally",ground_spawn__radius,eid,skip,ground_spawn__next == 0.0)
    if target.empty()
      if ground_spawn__next == 0.0
        print("WTOFFLINE GROUND_SPAWN wait human preferred={preferred}\n")
      ground_spawn__next = act.curTime+0.25
      return
    ground_spawn__position = get_area_center_by_name(target)
    ground_spawn__holding = true
    wtoffline_request__target := target
    print("WTOFFLINE GROUND_SPAWN reserved human request={uint(eid)} preferred={preferred} target={target} pos={ground_spawn__position} radius={ground_spawn__radius}\n")
  wtoffline_request__done = true
  wtoffline_request__pending = -1.0
  using() <| $(var blk : DataBlock)
    add(blk, "object", "player")
    add(blk, "object_type", wtoffline_request__initial ? "isAlive" : "isKilled")
    add(blk, "target", "{wtoffline_request__target}")
    add(blk, "unit_class", wtoffline_request__unit)
    add(blk, "model", wtoffline_request__unit)
    add(blk, "weaponPreset", wtoffline_request__weapon)
    for modification in split(wtoffline_request__mods, ";")
      if !modification.empty()
        add(blk, "modification", modification)
    add(blk, "applyAllMods", false)
    add(blk, "type", wtoffline_request__kind)
    // The native changeUnit parser defaults every omitted ammo count to zero.
    // As in the original tutorial actions, request a full, capacity-clamped load.
    add(blk, "bullets0", wtoffline_request__bullets0)
    add(blk, "bullets1", wtoffline_request__bullets1)
    add(blk, "bullets2", wtoffline_request__bullets2)
    add(blk, "bullets3", wtoffline_request__bullets3)
    add(blk, "bulletsCount0", wtoffline_request__count0)
    add(blk, "bulletsCount1", wtoffline_request__count1)
    add(blk, "bulletsCount2", wtoffline_request__count2)
    add(blk, "bulletsCount3", wtoffline_request__count3)
    if !wtoffline_request__payload.empty()
      if !datablock_load(blk, wtoffline_request__payload)
        ground_spawn__holding = false
        print("WTOFFLINE native spawn payload load failed\n")
        return
    if ground_spawn__holding
      DagorDataBlock::set(blk,"target","{wtoffline_request__target}")
    call_mission_action("changeUnit", blk)
  print("WTOFFLINE native replacement loading unit={wtoffline_request__unit} target={wtoffline_request__target}\n")

// changeUnit queues a resource/creation job. Positioning immediately after that
// call still addresses the old actor. The native init event is the handover.
[es(tag=server, on_appear, on_event=EventUnitDelayedStatusChanged, after=unit_init_completed_es)]
def wtoffline_place_initialized_replacement_es(evt : Event;
                                                eid : EntityId;
                                                unit__missionName : string;
                                                unit__className : string;
                                                unit__ref : UnitRef;
                                                active : bool const?)
  if (active != null && !*active) || unit__ref.unit == null || !unit__ref.unit.isAlive || unit__ref.unit.isDelayed
    return
  if wtoffline_player_actor(unit__missionName)
    query() <| $ [es] (wtoffline_request__unit : string; ground_spawn__managed : bool = false; wtoffline_request__target : string;
                        wtoffline_request__airControl : bool;
                        wtoffline_request__payload : string;
                        var wtoffline_request__carrierRequired : bool&;
                        var wtoffline_request__carrierActor : das_string&;
                        wtoffline_request__previousEid : EntityId; var wtoffline_request__readyEid : EntityId&;
                        var wtoffline_request__pending : float&)
      if wtoffline_request__pending != -1.0 || eid == wtoffline_request__previousEid || !ends_with(unit__className, wtoffline_request__unit)
        return
      // Set before the action, which can itself dispatch another active event.
      wtoffline_request__readyEid = eid
      if ground_spawn__managed && unit__ref.unit.isGroundModel
        wtoffline_request__pending = -3.0
        return
      wtoffline_request__pending = -2.0
      if !wtoffline_place_requested_carrier(unit__missionName, wtoffline_request__payload, wtoffline_request__carrierRequired, wtoffline_request__carrierActor)
        wtoffline_place_replacement(unit__missionName, wtoffline_request__target, wtoffline_request__airControl)
      print("WTOFFLINE player native init placement target={wtoffline_request__target} pos={unit__ref.unit.pos}\n")
  elif starts_with(unit__missionName, "ally_") || starts_with(unit__missionName, "enemy_")
    query() <| $ [es] (wtoffline_bot__actor : string; ground_spawn__managed : bool = false; wtoffline_bot__target : string;
                        wtoffline_bot__unit : string;
                        var wtoffline_bot__readyEid : EntityId&;
                        wtoffline_bot__done : bool; var wtoffline_bot__pending : float&)
      if !wtoffline_bot__done || wtoffline_bot__pending <= 0.0 || (wtoffline_bot__actor != unit__missionName && "{wtoffline_bot__actor}_0" != unit__missionName)
        return
      if !wtoffline_bot__unit.empty() && !ends_with(unit__className, wtoffline_bot__unit)
        return
      wtoffline_bot__readyEid = eid
      if ground_spawn__managed && unit__ref.unit.isGroundModel
        wtoffline_bot__pending = -2000.0
        return
      wtoffline_bot__pending = -1.0
      wtoffline_place_replacement(unit__missionName, wtoffline_bot__target)
      print("WTOFFLINE AI native init placement actor={unit__missionName} target={wtoffline_bot__target} pos={unit__ref.unit.pos}\n")

[es(tag=server)]
def wtoffline_finish_respawn_es(act : UpdateStageInfoAct; var ground_spawn__holding : bool&;
                               wtoffline_request__unit : string;
                               wtoffline_request__target : string;
                               wtoffline_request__payload : string;
                               wtoffline_request__readyEid : EntityId;
                               wtoffline_request__airControl : bool;
                               wtoffline_request__carrierRequired : bool;
                               wtoffline_request__carrierActor : string;
                               wtoffline_request__initial : bool;
                               var wtoffline_request__pending : float&;
                               var wtoffline_request__controlWindow : float&)
  if wtoffline_request__airControl && wtoffline_request__pending == 0.0 && wtoffline_request__controlWindow > 0.0
    wtoffline_request__controlWindow -= act.dt
    var player = player_get_local()
    if player != null
      query(wtoffline_request__readyEid) <| $ [es] (eid : EntityId; unit__ref : UnitRef; unit__className : string)
        if unit__ref.unit != null && unit__ref.unit.isAlive && ends_with(unit__className, wtoffline_request__unit)
          let controlled = getControlledUnit(*player)
          if controlled == null || controlled.eid != eid
            setControlledUnit(*player, eid)
            print("WTOFFLINE native deployment control restored eid={eid}\n")
  if wtoffline_request__pending == -2.0
    query(wtoffline_request__readyEid) <| $ [es] (eid : EntityId; var unit__ref : UnitRef&;
                        unit__missionName : string; unit__className : string)
      if wtoffline_player_actor(unit__missionName) && unit__ref.unit != null && unit__ref.unit.isAlive && ends_with(unit__className, wtoffline_request__unit)
        // A matching live model can exist before placement has finished.
        // Only acknowledge it at the requested native spawn, never at its wreck.
        var displacement = unit__ref.unit.pos - get_area_center_by_name(wtoffline_request__target)
        if wtoffline_request__carrierRequired
          if !wtoffline_at_requested_carrier(unit__ref.unit, wtoffline_request__carrierActor)
            return
          displacement = float3(0.0)
        // Ground and naval spawns snap to their native terrain/water surface.
        let navalStand = starts_with(wtoffline_request__target, "player_native_spawn_boats_") || starts_with(wtoffline_request__target, "player_native_spawn_ships_")
        if wtoffline_request__airControl || navalStand || as_gm(unit__ref.unit) != null || starts_with(wtoffline_request__target, "player_heli_") || wtoffline_request__target == "player_airfield_spawn"
          displacement.y = 0.0
        if length_sq(displacement) > 400.0
          return
        if wtoffline_request__airControl
          var player = player_get_local()
          if player == null
            return
          let controlled = getControlledUnit(*player)
          if controlled == null || controlled.eid != eid
            setControlledUnit(*player, eid)
          let confirmed = getControlledUnit(*player)
          if confirmed == null || confirmed.eid != eid
            return
          // Keep the exact handoff through the queued GUI/HUD activation, not
          // indefinitely; subsequent genuine death/spectating stays native.
          wtoffline_request__controlWindow = 0.75
        if as_gm(unit__ref.unit) == null
          using() <| $(var payload : DataBlock)
            if datablock_load(payload, wtoffline_request__payload)
              let runway = datablock_getStr(payload, "offlineLandRunway", "")
              if !runway.empty() && wtoffline_request__target == "player_airfield_spawn"
                // Same group-target action as the original fighter missions.
                // It grounds the wheels, sets the parking attitude and clears
                // flight motion for this airframe, including taildraggers.
                using() <| $(var park : DataBlock)
                  add(park, "runwayName", runway)
                  add(park, "objects", "player")
                  add(park, "takeoffInterval", 0.0)
                  call_mission_action("spawnOnAirfield", park)
                print("WTOFFLINE native land runway unit={wtoffline_request__unit} runway={runway}\n")
              let fuel = datablock_getReal(payload, "fuel", -1.0)
              if fuel >= 0.0
                using() <| $(var settings : DataBlock)
                  add(settings, "object", unit__missionName)
                  add(settings, "fuel", clamp(fuel, 30.0, 100.0))
                  add(settings, "resetInitialFuel", true)
                  call_mission_action("unitSetProperties", settings)
                print("WTOFFLINE selected spawn fuel unit={wtoffline_request__unit} percent={fuel}\n")
        if starts_with(wtoffline_request__target, "player_heli_") || wtoffline_request__target == "player_airfield_spawn"
          // The target already contains the prefab's actual parking offset.
          // Do not teleport a live aircraft after it becomes visible.
          print("WTOFFLINE airport stand ready unit={wtoffline_request__unit} target={wtoffline_request__target} pos={unit__ref.unit.pos}\n")
          if wtoffline_request__target == "player_airfield_spawn"
            query(eid) <| $ [es] (var plane_net_phys : PlaneActor&)
              plane_net_phys.phys |> flight_model_forceGear(1.0)
          if starts_with(wtoffline_request__target, "player_heli_")
            var heading = get_area_center_by_name("battle_center") - unit__ref.unit.pos
            heading.y = 0.0
            if length_sq(heading) > 1.0
              let forward = normalize(heading)
              let up = float3(0.0, 1.0, 0.0)
              unit__ref.unit |> setOrientation(forward, up)
        if wtoffline_request__initial
          // Clear an active device before the first deployment hands the unit to the HUD.
          let unit = unit__ref.unit
          let entryNightVision = unit.curNightVisionRenderMode
          if entryNightVision != 0
            for attempt in range(0, 8)
              if unit.curNightVisionRenderMode == 0
                break
              unit |> changeNightVisionType()
            print("WTOFFLINE entry night vision unit={wtoffline_request__unit} before={entryNightVision} after={unit.curNightVisionRenderMode}\n")
        createEntity("wtoffline_combat_record") <| $(init)
          init |> set("wtoffline_event__kind", "spawn_ready")
          init |> set("wtoffline_event__offender", eid)
          init |> set("wtoffline_event__part", wtoffline_request__unit)
        if ground_spawn__holding
          ground_spawn__holding = false
          let arrival = unit__ref.unit.pos
          let clear = ground_spawn_clear_at(arrival,ground_spawn_unit_radius(unit__ref.unit),INVALID_ENTITY_ID,eid)
          print("WTOFFLINE GROUND_SPAWN published human eid={uint(eid)} target={wtoffline_request__target} x={arrival.x} y={arrival.y} z={arrival.z} clear={clear}\n")
        wtoffline_request__pending = 0.0
    return

// Original mission actions only: normal helicopter movement to an overhead
// objective. No velocity, orientation, position or collision override is used.
def wtoffline_begin_heli_departure(actor : string; target : string) : bool
  let overhead = "{target}_takeoff"
  using() <| $(var properties : DataBlock)
    add(properties, "object", actor)
    add(properties, "aiEnabled", true)
    add(properties, "enginesEnabled", true)
    add(properties, "takeoffPermission", true)
    add(properties, "stayOnGround", false)
    add(properties, "cannotMove", false)
    add(properties, "lockSpeed", false)
    add(properties, "throttle", 110.0)
    add(properties, "targetAir", false)
    add(properties, "targetGnd", false)
    add(properties, "attack_type", "hold_fire")
    call_mission_action("unitSetProperties", properties)
  if get_area_center_by_name(overhead) == float3(0.0)
    return false
  using() <| $(var move : DataBlock)
    add(move, "object", actor)
    add(move, "target", overhead)
    add(move, "move_type", "move")
    add(move, "follow_target", false)
    add(move, "shouldKeepFormation", false)
    add(move, "shouldKeepAirFormation", false)
    add(move, "fastClimb", false)
    add(move, "destTimeMode", false)
    add(move, "afterburner", starts_with(target, "bot_airfield_"))
    add(move, "waypointReachedDist", 10.0)
    call_mission_action("unitMoveTo", move)
  return true

def wtoffline_heli_departure_clear(position : float3; clearance : float = 30.0) : bool
  let traceStart = float3(position.x, position.y + 1000.0, position.z)
  var traceDistance = 3000.0
  if !tracedown_normalized(traceStart, traceDistance, ETF_LMESH | ETF_HEIGHTMAP | ETF_RI | ETF_RI_PHYS | ETF_STRUCTURES)
    return false
  // Local policy: actual unit center must clear terrain/prefab collision by
  // 30m before horizontal transit or attack. This is not an official AI limit.
  return position.y - (traceStart.y - traceDistance) >= clearance

[es(tag=server, no_order)]
def wtoffline_finish_bot_respawn_es(act : UpdateStageInfoAct; var ground_spawn__holding : bool&;
                                   wtoffline_bot__actor : string;
                                   wtoffline_bot__unit : string;
                                   wtoffline_bot__target : string;
                                   wtoffline_bot__flightPayload : string;
                                   wtoffline_bot__combatSafety : bool;
                                   wtoffline_bot__groundAttack : bool;
                                   var wtoffline_bot__readyEid : EntityId&;
                                   var wtoffline_bot__pending : float&)
  // -1 waits for placement; -2..-47 measures a real departure; -1000 is a
  // failed departure with combat withheld. The existing positive init state
  // remains untouched, so neither waiting nor timeout creates another life.
  let helicopter = starts_with(wtoffline_bot__target, "bot_heli_") && !wtoffline_bot__flightPayload.empty()
  let staged = helicopter || (starts_with(wtoffline_bot__target, "bot_airfield_") && !wtoffline_bot__flightPayload.empty())
  let departing = staged && wtoffline_bot__pending <= -2.0 && wtoffline_bot__pending > -1000.0
  if wtoffline_bot__pending != -1.0 && !departing
    return
  if departing
    wtoffline_bot__pending -= act.dt
    if wtoffline_bot__pending <= -122.0
      wtoffline_bot__pending = -1000.0
      print("WTOFFLINE AI helicopter departure timed out actor={wtoffline_bot__actor} eid={wtoffline_bot__readyEid}; combat withheld\n")
      return
  query() <| $ [es] (eid : EntityId; unit__missionName : string; unit__className : string; unit__ref : UnitRef)
    if (unit__missionName != wtoffline_bot__actor && unit__missionName != "{wtoffline_bot__actor}_0") || unit__ref.unit == null
      return
    if unit__className != wtoffline_bot__unit && !ends_with(unit__className, "/{wtoffline_bot__unit}")
      return
    if !!wtoffline_bot__readyEid && eid != wtoffline_bot__readyEid
      return
    if !unit__ref.unit.isAlive
      if !!wtoffline_bot__readyEid
        ground_spawn__holding = false
        wtoffline_bot__pending = 0.0
        print("WTOFFLINE AI departure stopped by actual death actor={wtoffline_bot__actor} eid={eid}\n")
      return
    if unit__ref.unit.isDelayed
      return
    if !departing
      var displacement = unit__ref.unit.pos - get_area_center_by_name(wtoffline_bot__target)
      if as_gm(unit__ref.unit) != null || as_ship(unit__ref.unit) != null || helicopter || starts_with(wtoffline_bot__target, "bot_airfield_")
        displacement.y = 0.0
      // Placement already acknowledged this exact EID at native init. A fast
      // airborne replacement can travel >20m before this first server update.
      // Retain stand checks for ground departures, not for an airborne jet.
      if (staged || as_gm(unit__ref.unit) != null || wtoffline_bot__flightPayload.empty()) && length_sq(displacement) > 400.0
        return
      wtoffline_bot__readyEid = eid
      if ground_spawn__holding
        ground_spawn__holding = false
        let arrival = unit__ref.unit.pos
        let clear = ground_spawn_clear_at(arrival,ground_spawn_unit_radius(unit__ref.unit),INVALID_ENTITY_ID,eid)
        print("WTOFFLINE GROUND_SPAWN published actor={unit__missionName} eid={uint(eid)} target={wtoffline_bot__target} x={arrival.x} y={arrival.y} z={arrival.z} clear={clear}\n")
      if staged
        if wtoffline_begin_heli_departure(wtoffline_bot__actor, wtoffline_bot__target)
          wtoffline_bot__pending = -2.0
          print("WTOFFLINE AI helicopter departure started actor={wtoffline_bot__actor} eid={eid} pos={unit__ref.unit.pos}\n")
        else
          wtoffline_bot__pending = -1000.0
          print("WTOFFLINE AI helicopter departure unavailable actor={wtoffline_bot__actor} eid={eid}; combat withheld\n")
        return
    elif !wtoffline_heli_departure_clear(unit__ref.unit.pos, helicopter ? 40.0 : 100.0)
      return
    var flightApplied = wtoffline_bot__flightPayload.empty()
    if !wtoffline_bot__flightPayload.empty()
      using() <| $(var actions : DataBlock)
        if datablock_load(actions, wtoffline_bot__flightPayload)
          actions |> datablock_for_each_block() <| $(action)
            let name = action.getBlockName
            if name == "unitSetProperties" || name == "unitMoveTo" || name == "unitAttackTarget" || name == "unitSetIndication"
              call_mission_action(name, action)
          flightApplied = true
    if staged && !flightApplied
      wtoffline_bot__pending = -1000.0
      print("WTOFFLINE AI helicopter flight payload unavailable actor={wtoffline_bot__actor} eid={eid}; combat withheld\n")
      return
    wtoffline_bot__pending = 0.0
    if !wtoffline_bot__flightPayload.empty()
      query(eid) <| $ [es] (var wtoffline_ai__airSafetyEnabled : bool&;
                              var wtoffline_ai__groundAir : bool&;
                              var wtoffline_ai__airHelicopter : bool&;
                              var wtoffline_ai__groundAttack : bool&;
                              var wtoffline_ai__casResume : bool&;
                              var wtoffline_ai__airFlightTarget : das_string&;
                              var wtoffline_ai__airAttackTarget : das_string&)
        wtoffline_ai__airSafetyEnabled = wtoffline_bot__combatSafety
        wtoffline_ai__groundAir = wtoffline_bot__combatSafety
        wtoffline_ai__airHelicopter = helicopter
        wtoffline_ai__groundAttack = wtoffline_bot__groundAttack
        wtoffline_ai__casResume = true
        let side = starts_with(unit__missionName, "ally_") ? "ally" : "enemy"
        let kind = helicopter ? "heli" : "air"
        wtoffline_ai__airFlightTarget := "bot_{kind}_objective_{side}"
        wtoffline_ai__airAttackTarget := side == "ally" ? "bot_air_targets_enemy" : "bot_air_targets_ally"
    if helicopter
      print("WTOFFLINE AI helicopter departure cleared actor={wtoffline_bot__actor} eid={eid} pos={unit__ref.unit.pos}\n")
    print("WTOFFLINE AI replacement ready actor={wtoffline_bot__actor} target={wtoffline_bot__target} pos={unit__ref.unit.pos}\n")

[es(tag=server, on_appear, REQUIRE_NOT=ground_spawn__managed)]
def wtoffline_bot_change_unit_es(evt : Event;
                                wtoffline_bot__actor : string;
                                wtoffline_bot__target : string;
                                wtoffline_bot__payload : string;
                                var wtoffline_bot__done : bool&)
  if wtoffline_bot__done
    return
  wtoffline_bot__done = true
  using() <| $(var blk : DataBlock)
    if !datablock_load(blk, wtoffline_bot__payload)
      print("WTOFFLINE AI replacement payload unavailable actor={wtoffline_bot__actor}\n")
      return
    call_mission_action("changeUnit", blk)
  print("WTOFFLINE native AI replacement loading actor={wtoffline_bot__actor} target={wtoffline_bot__target}\n")

[es(tag=server, REQUIRE=ground_spawn__managed)]
def ground_spawn_wtoffline_bot_change_unit_es(act : UpdateStageInfoAct; eid : EntityId; var ground_spawn__holding : bool&; var ground_spawn__radius : float&;
                               var ground_spawn__position : float3&; var ground_spawn__next : float&;
                                wtoffline_bot__unit : string;
                                wtoffline_bot__actor : string;
                                var wtoffline_bot__target : das_string&;
                                wtoffline_bot__payload : string;
                                var wtoffline_bot__done : bool&)
  if wtoffline_bot__done || act.curTime < ground_spawn__next
    return
  using() <| $(var blk : DataBlock)
    if !datablock_load(blk, wtoffline_bot__payload)
      wtoffline_bot__done = true
      print("WTOFFLINE AI replacement payload unavailable actor={wtoffline_bot__actor}\n")
      return
    if datablock_getStr(blk,"type","") == "tank"
      let preferred = "{wtoffline_bot__target}"
      let side = starts_with(wtoffline_bot__actor,"ally_") ? "ally" : starts_with(wtoffline_bot__actor,"enemy_") ? "enemy" : ""
      ground_spawn__radius = ground_spawn_model_radius(wtoffline_bot__unit)
      let target = ground_spawn_choose(preferred,side,ground_spawn__radius,eid,INVALID_ENTITY_ID,ground_spawn__next == 0.0)
      if target.empty()
        if ground_spawn__next == 0.0
          print("WTOFFLINE GROUND_SPAWN wait actor={wtoffline_bot__actor} preferred={preferred}\n")
        ground_spawn__next = act.curTime+0.25
        return
      ground_spawn__holding = true
      ground_spawn__position = get_area_center_by_name(target)
      wtoffline_bot__target := target
      DagorDataBlock::set(blk,"target",target)
      print("WTOFFLINE GROUND_SPAWN reserved actor={wtoffline_bot__actor} preferred={preferred} target={target} pos={ground_spawn__position} radius={ground_spawn__radius}\n")
    wtoffline_bot__done = true
    call_mission_action("changeUnit", blk)
    print("WTOFFLINE native AI replacement loading actor={wtoffline_bot__actor} target={wtoffline_bot__target}\n")

[es(tag=server, on_appear)]
def wtoffline_bleed_team_tickets_es(evt : Event; eid : EntityId;
                                   wtoffline_tickets__team : int;
                                   wtoffline_tickets__amount : int;
                                   wtoffline_tickets__percent : bool;
                                   wtoffline_tickets__valueVar : string;
                                   wtoffline_tickets__allowBuilder : bool)
  if (wtoffline_tickets__team == 1 || wtoffline_tickets__team == 2) && wtoffline_tickets__amount > 0
    if wtoffline_tickets__allowBuilder
      using() <| $(var blk : DataBlock)
        add(blk, "team", wtoffline_tickets__team == 1 ? "A" : "B")
        add(blk, "valueSystem", wtoffline_tickets__percent ? "percentage" : "amount")
        add(blk, "value", -wtoffline_tickets__amount)
        if !wtoffline_tickets__valueVar.empty()
          add(blk, "var", wtoffline_tickets__valueVar)
        add(blk, "ignoreSingleMissions", false)
        call_mission_action("gameMPChangeScore", blk)
    else
      change_mp_tickets_for_team(wtoffline_tickets__team, -wtoffline_tickets__amount)
  destroyEntity(eid)

[es(tag=server, on_appear)]
def wtoffline_end_matched_battle_es(evt : Event; wtoffline_end__won : bool; wtoffline_end__debriefingDelay : int)
  print("WTOFFLINE native mission completion won={wtoffline_end__won} debriefDelay={wtoffline_end__debriefingDelay}\n")
  using() <| $(var blk : DataBlock)
    add(blk, "timer", false)
    add(blk, "debriefingTimer", wtoffline_end__debriefingDelay)
    call_mission_action(wtoffline_end__won ? "missionCompleted" : "missionFailed", blk)

[es(tag=server)]
def wtoffline_ai_retaliation_es(evt : EventUnitDamage;
                               eid : EntityId;
                               wtoffline_ai__enabled : bool;
                               var wtoffline_ai__attacker : EntityId&;
                               var wtoffline_ai__alertTime : float&;
                               var wtoffline_ai__think : float&)
  if wtoffline_ai__enabled && evt.damage > 0.0 && !!evt.offender.eid && evt.offender.eid != eid
    wtoffline_ai__attacker = evt.offender.eid
    wtoffline_ai__alertTime = 8.0
    // Reconsider an actual damaging attacker on the next simulation update.
    // Native visibility, weapon traverse, reload and accuracy remain in charge.
    wtoffline_ai__think = 0.0

// The user's updated ground policy removes report/hearing-driven pre-aim.
// Close-range turret acquisition below replaces it, still using the original
// visibility-aware aimer and never rotating a vehicle or manufacturing a hit.

// Ask the original repair/extinguisher systems to perform the action. Their
// module, consumable, cooldown and damaged-part checks remain authoritative.
[es(tag=server, no_order)]
def wtoffline_ai_service_es(act : UpdateStageInfoAct; eid : EntityId;
                            unit__missionName : string; task_speed__ordinary : bool; task_speed__gearing : float2;
                            var unit__ref : UnitRef&; wtoffline_ai__enabled : bool;
                            var wtoffline_ai__serviceThink : float&;
                            var wtoffline_ai__servicing : bool&;
                            var wtoffline_ai__repairAssisted : bool&;
                            var wtoffline_ai__routeGoal : int&;
                            wtoffline_ai__leftTrackBroken : bool;
                            wtoffline_ai__rightTrackBroken : bool;
                            fire_damage__isBurn : bool;
                            repair_system_remaining_repair_time : float;
                            repair_system_delay_time_to_repair : float;
                            repair_system_state : uint;
                            repair_system_speed_multiplier : float;
                            repair_system_repair_hp_multiplier : float;
                            repair_system_parts_id : PartIdList;
                            repair_system_parts_state : UInt32List;
                            repair_system_parts_hp : Point4List)
  if !wtoffline_ai__enabled || unit__ref.unit == null || !unit__ref.unit.isAlive || unit__ref.unit.isDelayed || as_gm(unit__ref.unit) == null
    return
  if repair_system_remaining_repair_time > 0.0 && get_flag(repair_system_state, RepairState.HAS_REPAIR_ASSISTANT)
    wtoffline_ai__repairAssisted = true
  wtoffline_ai__serviceThink -= act.dt
  if wtoffline_ai__serviceThink > 0.0
    return
  wtoffline_ai__serviceThink = 2.0
  let needsRepair = is_repair_needed(unit__ref.unit, repair_system_state,
    repair_system_speed_multiplier, repair_system_repair_hp_multiplier,
    repair_system_parts_id, repair_system_parts_state, repair_system_parts_hp,
    true, true, false, false) // Native can_start_repair uses full_repair=false.
  let servicing = fire_damage__isBurn || needsRepair || (wtoffline_ai__leftTrackBroken && wtoffline_ai__rightTrackBroken) || repair_system_remaining_repair_time > 0.0 || repair_system_delay_time_to_repair > 0.0
  if servicing != wtoffline_ai__servicing
    using() <| $(var blk : DataBlock)
      add(blk, "object", unit__missionName)
      add(blk, "lockSpeed", servicing)
      let ordinary = task_speed__ordinary && !unit__ref.unit.isHumanPlayer
      let speed = servicing ? 0.0 : ordinary ? mission_drive_cruise(unit__ref.unit,task_speed__gearing.x,0.85)*3.6 : 70.0
      if servicing || speed > 0.0
        add(blk, "speed", speed)
      call_mission_action("unitSetProperties", blk)
  if servicing
    set_destination_way_point(unit__ref.unit, "HALT", unit__ref.unit.unitTm, 0.0)
    if fire_damage__isBurn
      sendEvent(eid, EventExtinguishSystemSetActive(active = true))
    elif needsRepair && repair_system_remaining_repair_time <= 0.0 && repair_system_delay_time_to_repair <= 0.0
      sendEvent(eid, EventRepairSystemRequestRepair(repair = true))
  elif wtoffline_ai__servicing
    // Re-plan once after service instead of leaving a halted vehicle forever.
    wtoffline_ai__routeGoal = -1
  wtoffline_ai__servicing = servicing

[es(tag=server)]
def wtoffline_ai_repair_complete_es(evt : EventRepairSystemOnStopRepair; eid : EntityId;
                                   wtoffline_ai__enabled : bool;
                                   var wtoffline_ai__leftTrackBroken : bool&;
                                   var wtoffline_ai__rightTrackBroken : bool&;
                                   var wtoffline_ai__repairAssisted : bool&)
  if !wtoffline_ai__enabled
    return
  if !evt.notFinished
    wtoffline_ai__leftTrackBroken = false
    wtoffline_ai__rightTrackBroken = false
  if !evt.notFinished && wtoffline_ai__repairAssisted
    createEntity("wtoffline_combat_record") <| $(init)
      init |> set("wtoffline_event__kind", "repair_assisted")
      init |> set("wtoffline_event__victim", eid)
      init |> set("wtoffline_event__offender", eid)
  wtoffline_ai__repairAssisted = false

// Apply configuration in the server world, including after a native changeUnit.
[es(tag=server, no_order)]
def wtoffline_configure_ai_es(act : UpdateStageInfoAct;
                              wtoffline_config__actor : string;
                              wtoffline_config__persona : int;
                              wtoffline_config__era : int;
                              wtoffline_config__antiAir : bool;
                              wtoffline_config__formationSlot : int;
                              wtoffline_config__hideIndication : bool;
                              var wtoffline_config__done : bool&)
  if wtoffline_config__done
    return
  // unit__ref must be mutable: set_gun_properties_from_mission takes the ground
  // model as an implicit mutable handle, and a const UnitRef yields a const&.
  query() <| $ [es] (eid : EntityId; unit__missionName : string; unit__className : string; var unit__ref : UnitRef&;
                      var wtoffline_ai__enabled : bool&;
                      var wtoffline_ai__persona : int&;
                      var wtoffline_ai__era : int&;
                      var wtoffline_ai__formationSlot : int&;
                      var wtoffline_ai__antiAir : bool&;
                      var tac__aaClass : int&)
    if unit__missionName != wtoffline_config__actor || unit__ref.unit == null || !unit__ref.unit.isAlive
      return
    wtoffline_ai__enabled = true
    wtoffline_ai__persona = wtoffline_config__persona
    wtoffline_ai__era = wtoffline_config__era
    wtoffline_ai__antiAir = wtoffline_config__antiAir
    wtoffline_ai__formationSlot = wtoffline_config__formationSlot
    wtoffline_config__done = true
    using() <| $(var blk : DataBlock)
      add(blk, "object", unit__missionName)
      // These are the native unitSetProperties names. Actor import instead
      // calls its RI switch props.moveSysTraceRI; that name is ignored here.
      add(blk, "movementTraceRI", true)
      add(blk, "avoidObstacles", true)
      // Preserve native building tracing/obstacle routing and full physics.
      // The extra predictive avoidance repeatedly brakes tanks near static RI.
      add(blk, "advancedCollisionAvoidance", as_gm(unit__ref.unit) == null)
      add(blk, "ignoreCollisions", false)
      if as_gm(unit__ref.unit) != null
        add(blk, "destroyRIByCollision", true)
      add(blk, "aiOrBotCanUseRepair", true)
      // Release the native speed cap at spawn. The service ES only sends this
      // when a repair starts or ends, so a freshly spawned bot otherwise keeps
      // the template default (setting__speed=0) and crawls to the objective.
      add(blk, "lockSpeed", false)
      add(blk, "speed", TAC_CRUISE_SPEED_KMH)
      // The native aimer follows these when it picks its own contacts. A tank
      // must never chase aircraft: the coaxial MG would otherwise spray at
      // every plane in range, which is both wrong and very visible.
      add(blk, "targetAir", wtoffline_ai__antiAir)
      add(blk, "targetGnd", true)
      call_mission_action("unitSetProperties", blk)
    var configuredGround = as_gm(unit__ref.unit)
    if configuredGround != null
      // Bind the native setting to this spawned roster unit. Applying the
      // full unit_init_params template here would reset unrelated parameters.
      addSubTemplate(eid, "wtoffline_ground_bot_physics") <| $(var init : ComponentsInitializer)
        set(init, "setting__forcePlayerPhysics", true)
      // As in the shipped nuclear-escalation convoy controller, make a living
      // ground vehicle an obstacle for other native AI movement systems.
      static_if typeinfo has_field<isObstacle>(type<GroundMoveSystem>)
        if configuredGround.moveSys != null
          configuredGround.moveSys.isObstacle = true
      // NOTE: IGroundModel only exposes slowWhenEnemyNear, slowWhenEnemyNearDistance,
      // maxNumAttackersPerTarget and maxNumAttackersPerTargetGroupIdx as read-only
      // here ("can't write to a constant value"), so the per-target attacker cap
      // has to go through a spawn template (aimer_custom_setting__*) instead.
      // Target spread is therefore not enabled in this build.
    if wtoffline_config__hideIndication
      using() <| $(var blk : DataBlock)
        add(blk, "target", unit__missionName)
        add(blk, "set", false)
        call_mission_action("unitSetIndication", blk)
    if wtoffline_config__antiAir
      // The tier table matches on the *class* name (ussr_pantsyr_s1,
      // us_nasams_launcher …). Passing the mission name ("enemy_12") made every
      // family lookup fail, so the missile tiers never applied at all.
      tac__aaClass = tac_aa_class(unit__className, wtoffline_ai__era)
      let aaReach = tac_aa_attack_range(tac__aaClass, wtoffline_ai__era)
      using() <| $(var blk : DataBlock)
        add(blk, "object", unit__missionName)
        // Missile tiers get a much higher shooting rate. A launcher either has a
        // firing solution or it does not, so the 0.45 gun-style throttle only
        // made it hesitate on the solutions it did have.
        add(blk, "accuracy", tac__aaClass >= 3 ? 0.7 : 0.45)
        add(blk, "effShootingRate", tac__aaClass >= 3 ? 1.0 : 0.45)
        call_mission_action("unitSetProperties", blk)
      print("TACTICORE aa class actor={unit__missionName} unit={unit__className} class={tac__aaClass} reach={aaReach}\n")
    elif configuredGround != null
      // v2: ground engagement envelope by era. The native aimer range is far
      // beyond a real crew's, so it is tightened to 1.2-2.4 km depending on the
      // match era; the turret starts tracking 400 m earlier than it may fire.
      let rangeMul = tac_era_mul(wtoffline_ai__era)
      // v2.3 firing table: the base band moved from 1200 to 1800 m because the
      // full-accuracy distance was stretched by 1.5. Reach and lethality are
      // decoupled on purpose — the accuracy at the new fire distance equals what
      // the old table had at its own fire distance, so a bot shoots no better,
      // it simply decides to shoot further out.
      let fireDist = 1800.0 * rangeMul
      let aimDist = 2400.0 * rangeMul
      (*configuredGround) |> set_gun_properties_from_mission(int(WeaponTriggerGroups.TRIGGER_GROUP_PRIMARY), false, aimDist, 0.0, fireDist, 0.0, 3000.0)
      (*configuredGround) |> set_gun_properties_from_mission(int(WeaponTriggerGroups.TRIGGER_GROUP_SECONDARY), false, aimDist, 0.0, fireDist, 0.0, 3000.0)
      // The machine gun is capped at 200 m of vertical reach. These calls reset
      // the ground model's aimer state, and a 2000 m ceiling let every tank turn
      // its roof MG on aircraft again — the exact regression the earlier build
      // fixed by never touching the gun groups.
      (*configuredGround) |> set_gun_properties_from_mission(int(WeaponTriggerGroups.TRIGGER_GROUP_MACHINE_GUN), false, fireDist, 0.0, fireDist, 0.0, 200.0)
      // Re-assert after the gun groups, because set_gun_properties rebuilds the
      // aimer tables and clears the air flag set before it.
      using() <| $(var blk : DataBlock)
        add(blk, "object", unit__missionName)
        add(blk, "targetAir", false)
        add(blk, "targetGnd", true)
        call_mission_action("unitSetProperties", blk)
      // Establish the fire mode at spawn instead of waiting for the first target
      // change: a tank that has not met anyone yet still needs to know it may
      // shoot on sight.
      set_unit_attack_type(unit__ref.unit, TAC_FIRE_AT_WILL ? "fire_at_will" : "attack_target")
      // Engine-side "fire on the move" switch (mission.das uses the same call).
      // Only era 2: a modern stabilised gun keeps its lay while the hull rolls,
      // while a WW2 tank has to stop or the shot goes into the dirt.
      if wtoffline_ai__era >= 2
        (*configuredGround) |> set_ignore_stop_for_fire(true)
      print("TACTICORE range actor={unit__missionName} era={wtoffline_ai__era} aim={aimDist} fire={fireDist}\n")
    let ground = as_gm(unit__ref.unit) != null
    print("WTOFFLINE native AI configured actor={unit__missionName} aa={wtoffline_ai__antiAir} ground={ground} delayed={unit__ref.unit.isDelayed} pos={unit__ref.unit.pos}\n")

[es(tag=server, on_appear, after=gm_force_player_physics_es, REQUIRE=wtoffline_ground_bot_physics)]
def wtoffline_ground_physics_applied_es(evt : Event; unit__missionName : string; setting__forcePlayerPhysics : bool)
  print("WTOFFLINE ground physics setting actor={unit__missionName} requestedPlayerPhysics={setting__forcePlayerPhysics}\n")

[es(tag=server)]
def wtoffline_capture_owner_es(evt : EventZoneCaptured;
                               wtoffline_map__capture0 : string;
                               wtoffline_map__capture1 : string;
                               wtoffline_map__capture2 : string;
                               var wtoffline_map__owner0 : int&;
                               var wtoffline_map__owner1 : int&;
                               var wtoffline_map__owner2 : int&)
  if !wtoffline_map__capture0.empty() && evt.areaId == get_area_id(wtoffline_map__capture0)
    wtoffline_map__owner0 = int(evt.army)
  if !wtoffline_map__capture1.empty() && evt.areaId == get_area_id(wtoffline_map__capture1)
    wtoffline_map__owner1 = int(evt.army)
  if !wtoffline_map__capture2.empty() && evt.areaId == get_area_id(wtoffline_map__capture2)
    wtoffline_map__owner2 = int(evt.army)

// Test a tank-width corridor in short terrain-following segments. A clear
// line between two elevated endpoints alone would miss a low wall or a dip.
def wtoffline_ground_corridor(start : float3; heading : float3; distance : float; halfWidth : float; var finish : float3&) : bool
  let flank = float3(-heading.z * halfWidth, 0.0, heading.x * halfWidth)
  var previous = start
  for segment in range(1, 5)
    let sample = start + heading * (distance * float(segment) * 0.25)
    let origin = float3(sample.x, previous.y + 40.0, sample.z)
    var drop = 90.0
    if !tracedown_normalized(origin, drop, ETF_LMESH | ETF_HEIGHTMAP)
      return false
    let next = float3(sample.x, origin.y - drop + 0.5, sample.z)
    if abs(next.y - previous.y) > distance * 0.25 * 0.55 + 0.4
      return false
    let delta = next - previous
    let len = length(delta)
    if len < 0.1
      return false
    let direction = delta / len
    let solids = ETF_RI | ETF_RI_PHYS | ETF_STRUCTURES
    for edge in range(-1, 2)
      let low = previous + flank * float(edge)
      let high = low + float3(0.0, 1.2, 0.0)
      // Two body-height samples distinguish a solid wall/container from a
      // crushable low fence. A single turret-height ray misses lower floors.
      if rayhit_normalized(low, direction, len, solids, -1) && rayhit_normalized(high, direction, len, solids, -1)
        return false
    previous = next
  finish = previous
  return true

[es(tag=server, no_order)]
def wtoffline_ai_objective_es(act : UpdateStageInfoAct;
                              var unit__ref : UnitRef&; team : int;
                              unit__missionName : string; task_speed__ordinary : bool; task_speed__gearing : float2; transform : float3x4;
                              wtoffline_ai__enabled : bool; wtoffline_ai__antiAir : bool;
                              wtoffline_ai__target : EntityId;
                              wtoffline_ai__servicing : bool;
                              wtoffline_ai__formationSlot : int;
                              var wtoffline_ai__routeThink : float&;
                              var wtoffline_ai__routeDistance : float&;
                              var wtoffline_ai__stalled : float&;
                              var wtoffline_ai__progressOrigin : float3&;
                              var wtoffline_ai__progressTime : float&;
                              var wtoffline_ai__routeGoal : int&;
                              var wtoffline_ai__routeWaypoint : float3&;
                              var tac__stuckCount : int&;
                              var tac__blockedGoal : int&;
                              var tac__blockedUntil : float&;
                              var tac__guardGoal : int&)
  if !wtoffline_ai__enabled || wtoffline_ai__antiAir || unit__ref.unit == null || !unit__ref.unit.isAlive || unit__ref.unit.isDelayed || as_gm(unit__ref.unit) == null
    return
  if wtoffline_ai__servicing
    return
  wtoffline_ai__routeThink -= act.dt
  if wtoffline_ai__routeThink > 0.0
    return
  // 3.5 s instead of 5 s: the decision cadence is what gates the first pull out
  // of the spawn and every recovery. The stall windows still add 5 s per
  // decision, so a stuck tank now needs ~7 s of wall clock instead of 10.
  wtoffline_ai__routeThink = 3.5
  tac__blockedUntil = max(0.0, tac__blockedUntil - 5.0)
  // Approach telemetry: one sample per decision so travel speed and idle share
  // can be measured from the mission log instead of inferred from prints.
  // route= lets the reader separate "parked at the objective" from "crawling on
  // the way there"; the raw median is dominated by tanks already holding a cap.
  var trackSpeed = length(unit__ref.unit.vel)
  print("TACTICORE track actor={unit__missionName} pos={unit__ref.unit.pos} speed={trackSpeed} route={wtoffline_ai__routeDistance} goal={wtoffline_ai__routeGoal}\n")
  query() <| $ [es] (wtoffline_map__capture0 : string; wtoffline_map__capture1 : string;
                      wtoffline_map__capture2 : string; wtoffline_map__owner0 : int;
                      wtoffline_map__owner1 : int; wtoffline_map__owner2 : int;
                      wtoffline_map__radius0 : float; wtoffline_map__radius1 : float;
                      wtoffline_map__radius2 : float)
    if wtoffline_map__capture0.empty()
      return
    // See the perception function: the aliased "team" parameter shadows our own
    // team, so every comparison inside a query needs this captured copy.
    let selfTeam = team
    // A cap we already own that has enemy vehicles inside is worth defending;
    // otherwise the whole team keeps pushing and trades caps instead of
    // holding them. Only presence inside the cap footprint is used here, never
    // an enemy position outside it.
    var defendGoal = -1
    var defendDistance = FLT_MAX
    if team > 0
      for guardIndex in range(0, 3)
        let owned = guardIndex == 0 ? wtoffline_map__owner0 : guardIndex == 1 ? wtoffline_map__owner1 : wtoffline_map__owner2
        if owned != team
          continue
        let ownedName = guardIndex == 0 ? wtoffline_map__capture0 : guardIndex == 1 ? wtoffline_map__capture1 : wtoffline_map__capture2
        if ownedName.empty()
          continue
        let ownedRadius = guardIndex == 0 ? wtoffline_map__radius0 : guardIndex == 1 ? wtoffline_map__radius1 : wtoffline_map__radius2
        let ownedCenter = get_area_center_by_name(ownedName)
        var intruders = 0
        query() <| $ [es] (team aka otherTeam : int; unit__ref aka other : UnitRef)
          if otherTeam <= 0 || otherTeam == selfTeam || other.unit == null || !other.unit.isAlive || other.unit.isDelayed
            return
          var offset = other.unit.pos - ownedCenter
          offset.y = 0.0
          if length(offset) <= ownedRadius + 40.0
            intruders++
        if intruders <= 0
          continue
        var toCap = ownedCenter - unit__ref.unit.pos
        toCap.y = 0.0
        let capDistance = length(toCap)
        if capDistance < defendDistance
          defendDistance = capDistance
          defendGoal = guardIndex
    var goal = 3
    var distance = FLT_MAX
    var goalArea = team == 1 ? "bot_spawn_enemy_0" : "bot_spawn_ally_0"
    var destination = get_area_center_by_name(goalArea)
    for index in range(0, 3)
      let owner = index == 0 ? wtoffline_map__owner0 : index == 1 ? wtoffline_map__owner1 : wtoffline_map__owner2
      if owner == team
        continue
      let name = index == 0 ? wtoffline_map__capture0 : index == 1 ? wtoffline_map__capture1 : wtoffline_map__capture2
      if name.empty()
        continue
      if index == tac__blockedGoal && tac__blockedUntil > 0.0
        continue
      let pos = get_area_center_by_name(name)
      var separation = pos - unit__ref.unit.pos
      separation.y = 0.0
      var assigned = 0
      query() <| $ [es] (team aka friendlyTeam : int; unit__ref aka friendly : UnitRef;
                          wtoffline_ai__routeGoal aka friendlyGoal : int)
        if friendlyTeam == selfTeam && friendly.unit != null && friendly.unit.isAlive && !friendly.unit.isDelayed && friendlyGoal == index
          assigned++
      // Commit to the chosen uncaptured point. Penalize crowded objectives only
      // when choosing a new one, so another tank moving cannot reverse our path.
      let dist = index == wtoffline_ai__routeGoal ? -1.0 : length(separation) + float(assigned) * 350.0
      if dist < distance
        goal = index
        goalArea = name
        destination = pos
        distance = dist
    // One third of the formation holds the threatened cap; the rest keeps
    // pushing. This is a role split inside the existing controller, not a
    // second controller.
    let guardCap = defendGoal >= 0 && wtoffline_ai__formationSlot % 3 == 0
    if guardCap
      goal = defendGoal
      goalArea = defendGoal == 0 ? wtoffline_map__capture0 : defendGoal == 1 ? wtoffline_map__capture1 : wtoffline_map__capture2
      destination = get_area_center_by_name(goalArea)
    tac__guardGoal = guardCap ? defendGoal : -1
    let radius = goal == 0 ? wtoffline_map__radius0 : goal == 1 ? wtoffline_map__radius1 : goal == 2 ? wtoffline_map__radius2 : 120.0
    let nativeCenter = destination
    // Spread the stopping positions inside the original cap footprint. After
    // all caps are held, approach the enemy spawn on separate lanes instead.
    let angle = float(wtoffline_ai__formationSlot) * 2.399963
    let spread = max(0.0, radius - 10.0) * 0.7 * sqrt(float(wtoffline_ai__formationSlot + 1) / 12.0)
    destination.x += cos(angle) * spread
    destination.z += sin(angle) * spread
    let laneName = "bot_goal_{unit__missionName}_{goal}"
    let lanePosition = get_area_center_by_name(laneName)
    var useLane = lanePosition != float3(0.0)
    if useLane
      destination = lanePosition
    // v2.1 patrol ring. goal == 3 means there is no uncaptured point left, and
    // the old code sent the whole team charging the enemy spawn, where it piled
    // up and stopped contributing. Instead each slot holds one of our caps on a
    // ring outside the capture radius with a slow sweep, so the team keeps
    // moving and keeps the ground it already took.
    if goal == 3
      let ringCap = wtoffline_ai__formationSlot % 3
      let ringName = ringCap == 0 ? wtoffline_map__capture0 : ringCap == 1 ? wtoffline_map__capture1 : wtoffline_map__capture2
      let ringBase = ringCap == 0 ? wtoffline_map__radius0 : ringCap == 1 ? wtoffline_map__radius1 : wtoffline_map__radius2
      if !ringName.empty()
        let ringCenter = get_area_center_by_name(ringName)
        let ringRadius = max(120.0, ringBase) + 55.0
        // Relocate about every 40 s instead of sweeping continuously. A ring
        // point that drifts at walking pace never gets reached, so the tank
        // orbits it forever — that is the "spins on the spot" the field saw.
        // Quantising the angle makes each slot drive to a new hold point and
        // then actually stop there.
        let ringPhase = floor(float(get_app().usefulTotalTime) / 40.0)
        let sweep = float(wtoffline_ai__formationSlot) * 2.399963 + ringPhase * 1.2
        destination = float3(ringCenter.x + cos(sweep) * ringRadius, ringCenter.y, ringCenter.z + sin(sweep) * ringRadius)
        useLane = false
    // Capture cylinders may be centred hundreds of metres above the playable
    // ground. Their volume centre is not a ground-vehicle navigation endpoint.
    let traceStart = float3(destination.x, max(destination.y, unit__ref.unit.pos.y) + 1000.0, destination.z)
    var groundDistance = 5000.0
    if tracedown_normalized(traceStart, groundDistance, ETF_LMESH | ETF_HEIGHTMAP)
      destination.y = traceStart.y - groundDistance
    else
      destination.y = unit__ref.unit.pos.y
    var structureDistance = 5000.0
    if tracedown_normalized(traceStart, structureDistance, ETF_RI | ETF_RI_PHYS | ETF_STRUCTURES) && traceStart.y - structureDistance > destination.y + 2.5
      // A spread point on a building roof is not a navigable tank destination.
      // Keep the original objective center instead of driving into that wall.
      destination = nativeCenter
      useLane = false
      let centerTrace = float3(destination.x, traceStart.y, destination.z)
      groundDistance = 5000.0
      if tracedown_normalized(centerTrace, groundDistance, ETF_LMESH | ETF_HEIGHTMAP)
        destination.y = centerTrace.y - groundDistance
    var horizontal = destination - unit__ref.unit.pos
    horizontal.y = 0.0
    let remaining = length(horizontal)
    if remaining < 6.0
      if wtoffline_ai__routeDistance >= 6.0
        set_destination_way_point(unit__ref.unit, "HALT", unit__ref.unit.unitTm, 0.0)
      wtoffline_ai__routeDistance = remaining
      wtoffline_ai__stalled = 0.0
      wtoffline_ai__progressTime = 0.0
      return
    let ordinary = task_speed__ordinary && !unit__ref.unit.isHumanPlayer
    // Full-throttle request. There is no throttle API for ground vehicles (the
    // only movement knobs the engine exposes are the speed argument and
    // block/unblock), so the equivalent of "pedal down" is to ask for the
    // vehicle's own top speed: mission_drive_cruise(..., 1.0) returns exactly
    // that, and ordinary_task_corner_speed still brakes for corners and for the
    // final approach. The old 0.85 was a permanent 15% lift on the pedal.
    let legFactor = remaining > 40.0 ? 1.0 : 0.85
    let cruiseRaw = ordinary ? mission_drive_cruise(unit__ref.unit,task_speed__gearing.x,legFactor) : TAC_CRUISE_SPEED_MPS
    let cruise = cruiseRaw >= 5.0 ? cruiseRaw : TAC_CRUISE_SPEED_MPS
    let gm = as_gm(unit__ref.unit)
    if goal != wtoffline_ai__routeGoal || gm.isShooting
      wtoffline_ai__progressOrigin = unit__ref.unit.pos
      wtoffline_ai__progressTime = 0.0
      wtoffline_ai__stalled = 0.0
      tac__stuckCount = 0
    else
      // A valid detour can increase distance to the cap. Measure net movement
      // over a whole avoidance window instead of cancelling every such detour.
      wtoffline_ai__progressTime += 5.0
      if wtoffline_ai__progressTime >= 5.0
        var progress = unit__ref.unit.pos - wtoffline_ai__progressOrigin
        progress.y = 0.0
        // Document 6: valid driving input, vehicle movable, yet under 1 m of
        // net movement in 5 s. A detour is measured over the same window.
        if length_sq(progress) < 1.0
          wtoffline_ai__stalled = 30.0
          tac__stuckCount++
        else
          wtoffline_ai__stalled = 0.0
          tac__stuckCount = 0
        wtoffline_ai__progressOrigin = unit__ref.unit.pos
        wtoffline_ai__progressTime = 0.0
    wtoffline_ai__routeDistance = remaining
    if wtoffline_ai__stalled >= 30.0 && tac__stuckCount >= 2
      // Downhill escape before giving up on the objective. A tank wedged on a
      // mountainside is usually still pointed uphill, and every corridor test
      // rejects ground steeper than its own limit — so the vehicle was left with
      // no order at all and simply sat there. Probe eight directions and drive
      // at the lowest ground within 18 m; on a slope that is the way back down,
      // which in practice means backing out along the track it climbed.
      var lowDir = float3(0.0)
      var lowDrop = 0.0
      var lowFound = false
      for sector in range(0, 8)
        let ang = float(sector) * 0.7854
        let dir = float3(cos(ang), 0.0, sin(ang))
        let probePos = unit__ref.unit.pos + dir * 18.0
        var probeFrom = float3(probePos.x, probePos.y + 25.0, probePos.z)
        var drop = 50.0
        if tracedown_normalized(probeFrom, drop, ETF_LMESH | ETF_HEIGHTMAP)
          let delta = probeFrom.y - drop - unit__ref.unit.pos.y
          if delta < -0.4 && delta < lowDrop
            lowDrop = delta
            lowDir = dir
            lowFound = true
      if lowFound
        var escTm = transform
        escTm[3] = unit__ref.unit.pos + lowDir * 14.0
        escTm[0] = lowDir
        escTm[1] = float3(0.0, 1.0, 0.0)
        escTm[2] = float3(-lowDir.z, 0.0, lowDir.x)
        set_destination_way_point(unit__ref.unit, "USE_SPLINE", escTm, 3.5)
        wtoffline_ai__routeGoal = -3
        wtoffline_ai__routeWaypoint = escTm[3]
        wtoffline_ai__routeDistance = 0.0
        wtoffline_ai__routeThink = 1.5
        tac__stuckCount = 0
        wtoffline_ai__stalled = 0.0
        print("TACTICORE downhill actor={unit__missionName} drop={int(lowDrop)}\n")
        return
      // Three failed 5 s windows on the same objective: treat this approach as
      // temporarily impassable and let the next decision pick another point.
      tac__blockedGoal = goal
      tac__blockedUntil = 30.0
      tac__stuckCount = 0
      wtoffline_ai__stalled = 0.0
      wtoffline_ai__routeGoal = -4
      wtoffline_ai__routeThink = 0.5 + float(wtoffline_ai__formationSlot % 5) * 0.2
      print("TACTICORE blocked actor={unit__missionName} goal={goal}\n")
      return
    // Drive straight at the chosen parking point in short verified segments.
    // The shipped convoy controller uses USE_SPLINE for ground vehicles; the
    // navmesh unitMoveTo to a capture area made the native follower orbit in
    // place. Keep a live segment until it is reached or the tank stalls.
    var toWaypoint = unit__ref.unit.pos - wtoffline_ai__routeWaypoint
    toWaypoint.y = 0.0
    // Preserve a progressing native obstacle path. Rebuild only after sustained
    // lack of progress; do not replace it with a straight route through houses.
    // A planned route (-5 mesh, -6 grid, -7 blind step) must be kept alive the
    // same way: it is still "our current route", it just is not the objective
    // index. Without this the mesh branch re-pathed every two seconds from the
    // new position, the first corner kept flipping sides, and the tank turned in
    // place — and each re-path also reset the mover while the gun was settling.
    let routeLive = goal == wtoffline_ai__routeGoal || (wtoffline_ai__routeGoal <= -5 && wtoffline_ai__routeGoal >= -7)
    if routeLive
      // Keep the live route until it is actually finished or the tank is
      // measurably stalled (under 1 m of net movement in a five second window).
      // The previous version rebuilt the waypoint whenever the reported speed
      // dipped below 1 m/s, so every stop to shoot restarted the whole spline
      // and the team read as if it kept searching for a path again.
      if wtoffline_ai__stalled < 30.0 && length_sq(toWaypoint) > 225.0
        return
      wtoffline_ai__stalled = 0.0
    // Combat cadence throttle only: while a ground target is close, re-plan a
    // little less often so a fresh order does not brake the hull mid-lay.
    // The earlier version *returned* here instead, which froze every tank that
    // had reached its waypoint with an enemy inside 700 m: it never re-issued a
    // drive order, so it sat in the middle of the road until something nudged
    // it. Never block the plan, only slow it down.
    if !!wtoffline_ai__target
      let combatTarget = get_unit_by_eid(wtoffline_ai__target)
      if combatTarget != null && as_gm(combatTarget) != null
        var combatDelta = combatTarget.pos - unit__ref.unit.pos
        combatDelta.y = 0.0
        if length(combatDelta) < 700.0
          wtoffline_ai__routeThink = max(wtoffline_ai__routeThink, 0.6)
    var forward = destination - unit__ref.unit.pos
    forward.y = 0.0
    // After an imminent wall, first get clear locally; do not immediately
    // recreate the same long route against that facade.
    let horizon = min(wtoffline_ai__routeGoal == -3 ? 45.0 : 75.0, length(forward))
    if horizon < 1.0
      return
    forward = normalize(forward)
    let side = wtoffline_ai__formationSlot % 2 == 0 ? 1.0 : -1.0
    let box = gm.bodyBoundingBox
    let halfWidth = max(1.0, max(abs(box.boxMin.z), abs(box.boxMax.z)) + 0.2)
    let halfLength = max(1.0, max(abs(box.boxMin.x), abs(box.boxMax.x)) + 0.2)
    // A full-body corridor fails between curbs and wrecks far more often than a
    // 60% corridor, so probe both widths before declaring the step blocked.
    let narrowWidth = max(1.0, halfWidth * 0.6)
    var clear = false
    // Heading actually chosen, in radians off the goal bearing. Logged when it is
    // a hard turn: a tank that alternates between +2.4 and -2.4 rad on
    // consecutive decisions is the "spins in place" the field reports.
    var chosenTurn = 0.0
    // Progressive reach: a straight 75 m line is often blocked by a single
    // corner, and halting for seconds each time is why tanks crawl. Try the
    // full horizon first, then progressively shorter verified steps.
    for width in fixed_array(halfWidth, narrowWidth)
      for reach in fixed_array(horizon, min(horizon, 45.0), min(horizon, 30.0), min(horizon, 18.0), min(horizon, 12.0))
        // Only headings within about 82 degrees of the goal are considered.
        // The old sweep went on to 135 and 180 degrees, and in a packed spawn or
        // a city corner those extremes are always "clear" because they point
        // back into open ground — the tank then turned around, drove, re-planned
        // and turned again. The logs show it: one actor picked 134 degrees 158
        // times in a single match and never left the spawn. Anything behind the
        // vehicle is a job for the A* planner below, not for a blind hop.
        for attempt in range(0, 7)
          // Alternating ±27, ±55, ±82 degrees around the goal bearing.
          let turn = float((attempt + 1) / 2) * 0.48 * (attempt % 2 == 0 ? side : -side)
          let dir = float3(forward.x * cos(turn) - forward.z * sin(turn), 0.0, forward.z * cos(turn) + forward.x * sin(turn))
          if wtoffline_ground_corridor(unit__ref.unit.pos,dir,reach,width,destination)
            chosenTurn = turn
            clear = true
            break
        if clear
          break
      if clear
        break
    if clear && abs(chosenTurn) > 1.2
      print("TACTICORE turn actor={unit__missionName} turn={int(chosenTurn * 57.2958)} goal={goal} dest={destination}\n")
    if !clear
      // Native navmesh first. The engine ships a full Recast/Detour pathfinder
      // (pathfinder::find_path, the same one the infantry AI walks with) and the
      // map's own navigation mesh is what it queries — that is the "map AI
      // guide" the field suspected. The local grid below stays as a fallback for
      // spots where the mesh is missing or the query returns nothing.
      var meshUsed = false
      var meshNote = "unloaded"
      if pathfinder_is_loaded()
        meshNote = "noproj"
        var navFrom = unit__ref.unit.pos
        var navGoal = destination
        // Project both ends onto the mesh with a 3 m tolerance. A tank parked
        // half a metre off the mesh (kerb, rubble, spawn ramp) used to make the
        // whole query fail.
        if project_to_nearest_navmesh_point(navFrom, 3.0) && project_to_nearest_navmesh_point(navGoal, 4.0)
          let extents = float3(halfWidth, FLT_MAX, halfLength)
          var meshPath : array<float3>
          meshNote = "failed"
          let meshResult = find_path(navFrom, navGoal, extents, 1.0, 0.7, null) <| $(path)
            meshPath := path
          if meshResult != FindPathResult.FPR_FAILED && length(meshPath) >= 2
            meshNote = "ok"
            // String-pull the mesh path: follow the farthest point a straight
            // corridor can reach instead of the immediate next node. Hugging
            // every node made the hull twitch at each corner; taking the long
            // sight-line keeps the hull steady and the gun settled.
            var meshAim = meshPath[1]
            for back in range(0, length(meshPath))
              let idx = length(meshPath) - 1 - back
              if idx <= 0
                break
              var cand = meshPath[idx] - unit__ref.unit.pos
              cand.y = 0.0
              let candLen = length(cand)
              if candLen < 8.0 || candLen > 70.0
                continue
              var candFinish = float3(0.0)
              if wtoffline_ground_corridor(unit__ref.unit.pos, cand / candLen, candLen, halfWidth * 0.9, candFinish)
                meshAim = meshPath[idx]
                break
            var meshTm = transform
            meshTm[3] = meshAim
            var meshDir = meshAim - unit__ref.unit.pos
            meshDir.y = 0.0
            if length_sq(meshDir) > 1.0
              meshTm[0] = normalize(meshDir)
              meshTm[1] = float3(0.0, 1.0, 0.0)
              meshTm[2] = float3(-meshTm[0].z, 0.0, meshTm[0].x)
            let meshSpeed = ordinary ? ordinary_task_corner_speed(unit__ref.unit, meshAim, cruise) : TAC_CRUISE_SPEED_MPS
            if meshSpeed > 0.0
              set_destination_way_point(unit__ref.unit, "USE_SPLINE", meshTm, meshSpeed)
              wtoffline_ai__routeGoal = -5
              wtoffline_ai__routeWaypoint = meshAim
              wtoffline_ai__routeThink = 2.0
              meshUsed = true
              print("TACTICORE navmesh actor={unit__missionName} steps={length(meshPath)} next={meshPath[1]}\n")
      if meshUsed
        return
      // No straight step is clear: ask the local A* for a route around the
      // buildings. Streets are tight, so retry with a narrower body before
      // giving up; a tank that fits a 1 m gap half-width is normal in a town.
      var route : array<float3>
      var planned = offline_navigation_plan(unit__ref.unit.pos, destination, halfWidth, 0.5, route)
      if !planned || length(route) <= 0
        planned = offline_navigation_plan(unit__ref.unit.pos, destination, max(1.0, halfWidth * 0.6), 0.6, route)
      if !planned || length(route) <= 0
        // Third tier, narrower than the vehicle footprint with a looser slope.
        // A street between two facades rarely offers a full-width corridor, and
        // the native MoveSys still corrects the final approach — measured on the
        // r37 lineage, which is where this ladder comes from.
        planned = offline_navigation_plan(unit__ref.unit.pos, destination, max(0.8, halfWidth * 0.4), 0.7, route)
      if planned && length(route) > 0
        var navTm = transform
        navTm[3] = route[0]
        var navDir = route[0] - unit__ref.unit.pos
        navDir.y = 0.0
        if length_sq(navDir) > 1.0
          navTm[0] = normalize(navDir)
          navTm[1] = float3(0.0, 1.0, 0.0)
          navTm[2] = float3(-navTm[0].z, 0.0, navTm[0].x)
        let navSpeed = ordinary ? ordinary_task_corner_speed(unit__ref.unit,route[0],cruise) : TAC_CRUISE_SPEED_MPS
        if navSpeed > 0.0
          set_destination_way_point(unit__ref.unit, "USE_SPLINE", navTm, navSpeed)
          wtoffline_ai__routeGoal = -6
          wtoffline_ai__routeWaypoint = route[0]
          wtoffline_ai__routeThink = 2.0
          print("TACTICORE nav actor={unit__missionName} steps={length(route)} next={route[0]}\n")
          return
      print("TACTICORE navfail actor={unit__missionName} mesh={meshNote} pos={unit__ref.unit.pos} dest={destination}\n")
      // Final fallback before freezing: a short blind hop. The native MoveSys
      // still runs obstacle avoidance, so a bumpy step is better than standing
      // still on rough ground where no strict corridor can be verified.
      var stepDir = forward
      var stepFound = false
      var stepReach = 12.0
      for attempt in range(0, 8)
        let turn = float(attempt) * 0.7854 * (attempt % 2 == 0 ? 1.0 : -1.0)
        let dir = float3(forward.x * cos(turn) - forward.z * sin(turn), 0.0, forward.z * cos(turn) + forward.x * sin(turn))
        let probe = unit__ref.unit.pos + dir * stepReach
        let from = float3(probe.x, probe.y + 30.0, probe.z)
        var drop = 60.0
        if tracedown_normalized(from, drop, ETF_LMESH | ETF_HEIGHTMAP)
          if abs(from.y - drop - unit__ref.unit.pos.y) <= 3.0
            stepDir = dir
            stepFound = true
            break
      if !stepFound
        // Nothing ahead has ground: back out first, then re-plan from a new
        // position instead of freezing against the obstacle.
        let back = float3(-forward.x, 0.0, -forward.z)
        let probe = unit__ref.unit.pos + back * 6.0
        let from = float3(probe.x, probe.y + 30.0, probe.z)
        var drop = 60.0
        if tracedown_normalized(from, drop, ETF_LMESH | ETF_HEIGHTMAP)
          if abs(from.y - drop - unit__ref.unit.pos.y) <= 3.0
            stepDir = back
            stepReach = 6.0
            stepFound = true
      if stepFound
        var stepTm = transform
        stepTm[3] = unit__ref.unit.pos + stepDir * stepReach
        stepTm[0] = stepDir
        stepTm[1] = float3(0.0, 1.0, 0.0)
        stepTm[2] = float3(-stepDir.z, 0.0, stepDir.x)
        set_destination_way_point(unit__ref.unit, "USE_SPLINE", stepTm, max(3.0, TAC_CRUISE_SPEED_MPS * 0.35))
        wtoffline_ai__routeGoal = -7
        wtoffline_ai__routeWaypoint = stepTm[3]
        wtoffline_ai__routeThink = 2.0
        print("TACTICORE step actor={unit__missionName} dir={stepDir}\n")
        return
      if wtoffline_ai__routeGoal != -2
        set_destination_way_point(unit__ref.unit, "HALT", unit__ref.unit.unitTm, 0.0)
      wtoffline_ai__routeGoal = -2
      // A blocked short corridor may open as other vehicles move. Give the
      // navmesh another chance after a staggered pause instead of staying put.
      wtoffline_ai__routeThink = 3.0 + float(wtoffline_ai__formationSlot % 5) * 0.2
      return
    wtoffline_ai__routeGoal = goal
    wtoffline_ai__routeWaypoint = destination
    var targetTm = transform
    targetTm[3] = destination
    var direction = destination - unit__ref.unit.pos
    direction.y = 0.0
    if length_sq(direction) > 1.0
      targetTm[0] = normalize(direction)
      targetTm[1] = float3(0.0, 1.0, 0.0)
      targetTm[2] = float3(-targetTm[0].z, 0.0, targetTm[0].x)
    let requestedRaw = ordinary ? ordinary_task_corner_speed(unit__ref.unit,destination,cruise) : TAC_CRUISE_SPEED_MPS
    // Zero means the per-model gear table was unavailable for this vehicle.
    // Falling back to the package cruise keeps the tank on our route instead of
    // leaving it to the native 6 km/h crawler, which is what orbits at spawn.
    let requested = requestedRaw > 0.0 ? requestedRaw : TAC_CRUISE_SPEED_MPS
    print("TACTICORE speed actor={unit__missionName} ordinary={ordinary} cruise={cruise} raw={requestedRaw} req={requested} remaining={remaining}\n")
    set_destination_way_point(unit__ref.unit, "USE_SPLINE", targetTm, requested)
    print("TACTICORE objective actor={unit__missionName} goal={goal} destination={destination}\n")

// A bounded near-hull check watches the actual velocity, including native
// navmesh travel between five-second route decisions. It does not slow a tank
// merely because buildings are beside it, or teleport a tank out of geometry.
[es(tag=server, after=wtoffline_ai_objective_es)]
def wtoffline_ai_wall_guard_es(act : UpdateStageInfoAct;
                               var unit__ref : UnitRef&;
                               unit__missionName : string;
                               wtoffline_ai__enabled : bool;
                               wtoffline_ai__servicing : bool;
                               wtoffline_ai__formationSlot : int;
                               var wtoffline_ai__obstacleThink : float&;
                               var wtoffline_ai__routeThink : float&;
                               var wtoffline_ai__routeGoal : int&;
                               var tac__wallHits : int&;
                               var wtoffline_ai__fleeing : bool&)
  if !wtoffline_ai__enabled || wtoffline_ai__servicing || unit__ref.unit == null || !unit__ref.unit.isAlive || unit__ref.unit.isDelayed || as_gm(unit__ref.unit) == null
    return
  wtoffline_ai__obstacleThink -= act.dt
  if wtoffline_ai__obstacleThink > 0.0
    return
  wtoffline_ai__obstacleThink = 0.5 + float(wtoffline_ai__formationSlot % 5) * 0.03
  var velocity = unit__ref.unit.vel
  velocity.y = 0.0
  let speed = length(velocity)
  // A tank stopped nose-first against a wall reports 0 m/s, and this guard used
  // to bow out right here — which left the two-window stall detector (about ten
  // seconds) as the only way out. Keep probing along the hull heading while
  // stationary: moving means "what am I about to hit", stopped means "what am I
  // already against".
  let idle = speed < 0.6
  var probeDir = float3(unit__ref.unit.unitTm[0].x, 0.0, unit__ref.unit.unitTm[0].z)
  if length_sq(probeDir) > 0.001
    probeDir = normalize(probeDir)
  else
    probeDir = float3(1.0, 0.0, 0.0)
  if !idle
    probeDir = velocity / speed
  let direction = probeDir
  let ground = as_gm(unit__ref.unit)
  let box = ground.bodyBoundingBox
  let halfWidth = max(1.0, max(abs(box.boxMin.z), abs(box.boxMax.z)) + 0.15)
  let halfLength = max(abs(box.boxMin.x), abs(box.boxMax.x))
  let distance = halfLength + min(6.0, 1.6 + speed * 0.3)
  let flank = float3(-direction.z * halfWidth, 0.0, direction.x * halfWidth)
  let low = unit__ref.unit.pos + float3(0.0, box.boxMin.y + 0.5, 0.0)
  // Stationary probes ignore dynamic objects: a queue of friendly tanks is not a
  // wall, and counting them is how the old idle watchdog ended up firing 880
  // times in one match.
  let solids = idle ? (ETF_STRUCTURES | ETF_LMESH) : (ETF_RI | ETF_RI_PHYS | ETF_STRUCTURES)
  var blocked = false
  for edge in range(-1, 2)
    let origin = low + flank * float(edge)
    let upper = origin + float3(0.0, 1.2, 0.0)
    if rayhit_normalized(origin, direction, distance, solids, -1) && rayhit_normalized(upper, direction, distance, solids, -1)
      blocked = true
  if !blocked
    tac__wallHits = 0
    return
  // A single sample against a moving column, a curb or a wreck used to trigger
  // a full stop. Require the same reading twice (about one second apart) before
  // touching the route; one bad frame is normal traffic.
  tac__wallHits++
  if tac__wallHits < (idle ? 3 : 2)
    return
  tac__wallHits = 0
  var escaped = false
  var forward = float3(unit__ref.unit.unitTm[0].x, 0.0, unit__ref.unit.unitTm[0].z)
  if length_sq(forward) > 0.001
    forward = normalize(forward)
    for attempt in range(0, 4)
      let turn = (0.9 + float(attempt) * 0.55) * (attempt % 2 == 0 ? 1.0 : -1.0)
      let dir = float3(forward.x * cos(turn) - forward.z * sin(turn), 0.0, forward.z * cos(turn) + forward.x * sin(turn))
      var finish = float3(0.0)
      if wtoffline_ground_corridor(unit__ref.unit.pos, dir, 16.0, halfWidth, finish)
        var escapeTm = unit__ref.unit.unitTm
        escapeTm[3] = finish
        set_destination_way_point(unit__ref.unit, "USE_SPLINE", escapeTm, TAC_CRUISE_SPEED_MPS * 0.6)
        escaped = true
        break
  wtoffline_ai__routeGoal = -3
  wtoffline_ai__routeThink = escaped ? 2.0 : 0.0
  if !escaped
    set_destination_way_point(unit__ref.unit, "HALT", unit__ref.unit.unitTm, 0.0)
  wtoffline_ai__fleeing = false
  print("TACTICORE wall actor={unit__missionName} escaped={escaped}\n")

// Native shoot-node matrices are also used by the shipped vehicle danger-zone
// systems. Test the real primary barrel, never the hull/turret root matrix.
// The native aimer retains vertical ballistics, penetration and visibility.
def wtoffline_ground_primary_barrel_aligned(unit : Unit?; target : Unit?) : bool
  if unit == null || target == null || unit.weap == null
    return true
  var hasBarrel = false
  var aligned = false
  let aimPoint = target.unitTm * target.boundingBox.center
  foreach_primary_gun(unit.weap.Weapons) <| $(var weapon)
    if weapon == null || as_gun(weapon) == null
      return
    var gunTm = IDENT_TM
    weapon_calcShootTm(weapon, unit.unitTm, gunTm)
    if length_sq(gunTm[3] - unit.pos) > 10000.0
      return
    var direction = gunTm[0]
    direction.y = 0.0
    var toTarget = aimPoint - gunTm[3]
    toTarget.y = 0.0
    // Unknown/vertical launchers are not blocked by a cannon-bearing rule.
    if !(length_sq(direction) > 0.001) || !(length_sq(toTarget) > 0.25)
      return
    hasBarrel = true
    if dot(normalize(direction), normalize(toTarget)) >= 0.9998477 // cos(1degree)
      aligned = true
  return !hasBarrel || aligned

// True when the vehicle actually carries a cannon. Used to tell a gun-missile
// hybrid (2S6, PGZ-09, LAV-AD) from a pure launcher (Crotale, Roland): the
// hybrid may defend itself on the ground, the launcher must not.
def wtoffline_has_primary_gun(unit : Unit?) : bool
  if unit == null || unit.weap == null
    return false
  var found = false
  foreach_primary_gun(unit.weap.Weapons) <| $(var weapon)
    if weapon != null && as_gun(weapon) != null
      found = true
  return found

// v2.4 muzzle obstruction. Three rays from the muzzle toward the target hull
// centre; two or more blocked means a real obstacle. A single blocked ray is
// almost always a fence, a hedge or a low wall — a tank shell goes straight
// through those, and treating them as cover is what makes a bot stare at a
// target it could clearly shoot.
def wtoffline_shot_blocked(unit : Unit?; target : Unit?) : bool
  if unit == null || target == null
    return false
  let aim = target.pos + float3(0.0, 1.2, 0.0)
  var muzzle = unit.pos + float3(0.0, 2.2, 0.0)
  if unit.weap != null
    foreach_primary_gun(unit.weap.Weapons) <| $(var weapon)
      if weapon != null
        var gunTm = IDENT_TM
        weapon_calcShootTm(weapon, unit.unitTm, gunTm)
        if length_sq(gunTm[3] - unit.pos) < 10000.0
          muzzle = gunTm[3]
  let toAim = aim - muzzle
  let dist = length(toAim)
  if dist < 8.0
    return false
  let shotDir = toAim / dist
  var blocked = 0
  for level in range(0, 3)
    let origin = muzzle + float3(0.0, float(level) * 0.55, 0.0)
    if rayhit_normalized(origin, shotDir, dist - 2.0, ETF_STRUCTURES | ETF_LMESH, -1)
      blocked++
  return blocked >= 2

// How close the primary barrel actually points at the target, in 3D. The older
// helper above only compares the horizontal heading, so a gun still elevating
// counted as "on target" and the tank fired into the dirt in front of it.
// Returns the worst barrel's dot product; 1.0 means nothing to check.
def wtoffline_ground_barrel_dot(unit : Unit?; target : Unit?) : float
  if unit == null || target == null || unit.weap == null
    return 1.0
  var worst = 1.0
  var hasBarrel = false
  let aimPoint = target.unitTm * target.boundingBox.center
  foreach_primary_gun(unit.weap.Weapons) <| $(var weapon)
    if weapon == null || as_gun(weapon) == null
      return
    var gunTm = IDENT_TM
    weapon_calcShootTm(weapon, unit.unitTm, gunTm)
    if length_sq(gunTm[3] - unit.pos) > 10000.0
      return
    let toTarget = aimPoint - gunTm[3]
    if !(length_sq(gunTm[0]) > 0.001) || !(length_sq(toTarget) > 0.25)
      return
    hasBarrel = true
    worst = min(worst, dot(normalize(gunTm[0]), normalize(toTarget)))
  return hasBarrel ? worst : 1.0

// Use the actual native LOS query and aimer; never manufacture hits or kills.
[es(tag=server, no_order)]
def wtoffline_ai_perception_es(act : UpdateStageInfoAct;
                               var unit__ref : UnitRef&;
                               unit__missionName : string; unit__className : string; task_speed__ordinary : bool; task_speed__gearing : float2;
                               transform : float3x4;
                               team : int;
                               wtoffline_ai__enabled : bool;
                               wtoffline_ai__antiAir : bool;
                               wtoffline_ai__persona : int;
                               wtoffline_ai__era : int;
                               wtoffline_ai__attacker : EntityId;
                               wtoffline_ai__servicing : bool;
                               var wtoffline_ai__fleeing : bool&;
                               var wtoffline_ai__alertTime : float&;
                               var wtoffline_ai__think : float&;
                               var tac__targetHold : float&;
                               var tac__scanPoll : float&;
                               var tac__aaClass : int&;
                               var tac__aaMode : int&;
                               var tac__aaBurst : float&;
                               var tac__aaRest : float&;
                               var wtoffline_ai__diagnosed : bool&;
                               var wtoffline_ai__airTarget : EntityId&;
                               var wtoffline_ai__target : EntityId&)
  if !wtoffline_ai__enabled || unit__ref.unit == null || !unit__ref.unit.isAlive || unit__ref.unit.isDelayed
    return
  if !wtoffline_ai__diagnosed
    wtoffline_ai__diagnosed = true
    print("TACTICORE perception active actor={unit__missionName} nativePos={unit__ref.unit.pos} ecsPos={transform[3]} team={team}\n")
  wtoffline_ai__alertTime = max(0.0, wtoffline_ai__alertTime - act.dt)
  tac__targetHold = max(0.0, tac__targetHold - act.dt)
  wtoffline_ai__think -= act.dt
  if wtoffline_ai__think > 0.0
    return
  // Faster decisions do not accelerate the native aimer or improve its shot.
  // The turret itself slews at the vehicle's own traverse rate, so the only way
  // to make the gun feel faster is to start it earlier: a shorter think interval
  // means the target is handed to the native aimer sooner.
  // v2.1 reaction cadence, tightened again: a veteran now re-decides every
  // 80 ms instead of 100, and a modern vehicle shaves a further 25%. Combined
  // with the aimer hand-off this is what lets a bot recover a swung turret
  // before the target has moved out of the sight picture.
  let thinkBase = wtoffline_ai__persona == 3 ? 0.08 : wtoffline_ai__persona == 1 ? 0.2 : 0.12
  let thinkMul = wtoffline_ai__era >= 2 ? 0.75 : wtoffline_ai__era == 1 ? 0.9 : 1.0
  wtoffline_ai__think = max(0.06, thinkBase * thinkMul)
  var gm = as_gm(unit__ref.unit)
  if gm == null
    return
  (*gm) |> set_check_visibility_target(true)
  // Function-scope flag, not a block local: the AA setup block and the target
  // scan are different scopes, and the scan runs inside a lambda where the unit
  // reference is const — the helper can only be called out here.
  var aaHasGun = false
  if wtoffline_ai__antiAir
    // Recomputed every think, not cached behind a "< 0" guard: a bot that
    // respawns into a different air-defence vehicle would otherwise keep the
    // first hull's tier for the rest of the match, which is how a 15 km site
    // battery ends up shooting on a 7 km field table.
    tac__aaClass = tac_aa_class(unit__className, wtoffline_ai__era)
    let aaReach = tac_aa_attack_range(tac__aaClass, wtoffline_ai__era)
    aaHasGun = wtoffline_has_primary_gun(unit__ref.unit)
    // Search radar stays on only for the tiers that actually have one. A tier 0
    // machine-gun AA with a 20 km radar order was the main reason aircraft died
    // before they could even be seen.
    gm.useSearchRadar = tac__aaClass >= 2
    using() <| $(var blk : DataBlock)
      add(blk, "object", unit__missionName)
      add(blk, "targetAir", true)
      // v2: gun and radar AA keep engaging ground targets when the sky is empty
      // instead of standing idle. Missile tiers do not: a 10 km site battery
      // firing its interceptors at a tank is a waste of the match, and machine
      // guns still only answer a ground target that shot at them.
      add(blk, "targetGnd", tac__aaClass == 1 || tac__aaClass == 2 || (tac__aaClass == 3 && aaHasGun) || wtoffline_ai__alertTime > 0.0)
      call_mission_action("unitSetProperties", blk)
    // Track a little further than the trigger distance so the turret is already
    // laid when the target enters the firing band. The ceiling carries the
    // bomber multiplier (1.2) so a large aircraft can actually be engaged at its
    // extended range; the per-target multiplier in tac_aa_mode still decides
    // whether this particular contact may be fired on.
    let aaCeiling = aaReach * 1.2
    let aaAim = aaCeiling * 1.5
    (*gm) |> set_gun_properties_from_mission(int(WeaponTriggerGroups.TRIGGER_GROUP_PRIMARY), false, aaAim, 0.0, aaCeiling, 0.0, 12000.0)
    (*gm) |> set_gun_properties_from_mission(int(WeaponTriggerGroups.TRIGGER_GROUP_SECONDARY), false, aaAim, 0.0, aaCeiling, 0.0, 12000.0)
    (*gm) |> set_gun_properties_from_mission(int(WeaponTriggerGroups.TRIGGER_GROUP_MACHINE_GUN), false, aaReach, 0.0, aaCeiling, 0.0, 2000.0)
    if wtoffline_ai__alertTime <= 0.0
      var aaHolding = false
      if !wtoffline_ai__servicing
        // v2b-1: gun and radar AA redeploy with the armour instead of parking at
        // the spawn for the whole match. It is the AA tiers that suffer from
        // this — a 1600 m cannon sitting at the spawn is 2 km behind the fight
        // after five minutes. Missile and site tiers keep their position: a 7 km
        // battery gains nothing by moving.
        if tac__aaClass >= 1 && tac__aaClass <= 2
          // Follow the nearest friendly ground unit rather than a centroid that
          // needs a crowd: AA usually spawns on its own pad, 800 m from the
          // armour, so a "two mates within 800 m" rule never fired and the
          // vehicle stayed at the spawn for the whole match.
          var anchor = float3(0.0)
          var bestGap = FLT_MAX
          var mates = 0
          let unitTeam = team
          query() <| $ [es] (team aka mateTeam : int; unit__ref aka mate : UnitRef;
                              wtoffline_ai__antiAir aka mateAA : bool)
            if mateTeam != unitTeam || mateAA || mate.unit == null || !mate.unit.isAlive
              return
            let gapToMate = length(mate.unit.pos - unit__ref.unit.pos)
            if gapToMate > 1600.0
              return
            mates++
            if gapToMate < bestGap
              bestGap = gapToMate
              anchor = mate.unit.pos
          if mates >= 1
            var toAnchor = anchor - unit__ref.unit.pos
            toAnchor.y = 0.0
            let gap = length(toAnchor)
            if gap > 380.0
              let dir = toAnchor / gap
              var aTm = transform
              aTm[3] = unit__ref.unit.pos + dir * min(gap - 300.0, 160.0)
              aTm[0] = dir
              aTm[1] = float3(0.0, 1.0, 0.0)
              aTm[2] = float3(-dir.z, 0.0, dir.x)
              set_destination_way_point(unit__ref.unit, "USE_SPLINE", aTm, TAC_CRUISE_SPEED_MPS * 0.5)
              aaHolding = true
        if !aaHolding
          set_destination_way_point(unit__ref.unit, "HALT", unit__ref.unit.unitTm, 0.0)
      wtoffline_ai__fleeing = false
    elif !wtoffline_ai__fleeing && !wtoffline_ai__servicing
      let attacker = get_unit_by_eid(wtoffline_ai__attacker)
      if attacker != null
        let away = unit__ref.unit.pos - attacker.pos
        if length(away) > 1.0
          var fleeTm = transform
          fleeTm[3] = unit__ref.unit.pos + normalize(away) * 300.0
          let ordinary = task_speed__ordinary && !unit__ref.unit.isHumanPlayer
          let speed = ordinary ? mission_drive_cruise(unit__ref.unit,task_speed__gearing.x,0.85) : TAC_CRUISE_SPEED_MPS
          if speed > 0.0
            set_destination_way_point(unit__ref.unit, "USE_SPLINE", fleeTm, speed)
            wtoffline_ai__fleeing = true
  // v2: ground vehicles discover by era. The plan called for 1.6/2.4/3.2 km, but
  // the field result was "the AI drives right past me and only notices after I
  // shoot it" — a crew that cannot see a tank at two kilometres is simply blind,
  // and halving the native range cost more than it bought. Raised to 2.5/3.75/5,
  // which still keeps engagements inside a realistic envelope.
  let vision = wtoffline_ai__antiAir ? (wtoffline_ai__era == 2 ? 20000.0 : 4500.0) : 2500.0 * tac_era_mul(wtoffline_ai__era)
  var nearest = vision
  var retaliationSelected = false
  var targetName = ""
  var targetEid = INVALID_ENTITY_ID
  var airName = ""
  var airEid = INVALID_ENTITY_ID
  // Non-AA vehicles record no air contact at all: the old 1500 m air radius made
  // every tank drop its ground target and chase passing aircraft with the coax
  // machine gun.
  var airDistance = wtoffline_ai__antiAir ? nearest : 0.0
  var smokeBlocked = false
  // The engaged target is re-measured every think so a hold decision never
  // reuses a stale distance, and a losing target cannot keep priority.
  var currentSeen = false
  var currentName = ""
  var currentDistance = FLT_MAX
  var bestIsAttacker = false
  // Per-think funnel counters: they say which filter removes every candidate
  // when no target is ever acquired.
  var scanSeen = 0
  var scanNear = 0
  var scanFace = 0
  var scanSmoke = 0
  var scanShare = 0
  // v2.4: threat ranking and hearing.
  // bestThreat is the score of the currently picked contact; `nearest` keeps its
  // old meaning (distance to the pick) because the barrel gate measures metres.
  var bestThreat = -FLT_MAX
  var hearEid = INVALID_ENTITY_ID
  var hearName = ""
  var hearDist = FLT_MAX
  var scanHeard = 0
  // Diagnostic for the recurring "the AI ignored me until I shot it" report:
  // the last decision about the human player and why it ended the way it did.
  // Printed on the same 20 s cadence as the funnel counters.
  var playerWhy = "-"
  var playerDist = -1.0
  var scanRaw = 0
  var scanTeam = 0
  var scanNull = 0
  var scanDead = 0
  var scanDelay = 0
  var scanName = 0
  // Legacy vehicle physics owns the current position. ECS transform can lag or
  // remain the creation matrix for mission-created vehicles.
  let eye = unit__ref.unit.pos + float3(0.0, 2.0, 0.0)
  // Capture our own team before the query: the lambda's aliased parameter is
  // still named "team", so comparing "otherTeam == team" inside it compares the
  // other entity with itself and rejects every candidate.
  let selfTeam = team
  query() <| $ [es] (eid : EntityId; unit__ref aka other : UnitRef;
                      unit__missionName aka otherName : string;
                      team aka otherTeam : int)
    scanRaw++
    if otherTeam == selfTeam || otherTeam <= 0
      scanTeam++
      if otherName == "player"
        playerWhy = otherTeam <= 0 ? "team0" : "team"
      return
    if other.unit == null
      scanNull++
      if otherName == "player"
        playerWhy = "null"
      return
    if !other.unit.isAlive
      scanDead++
      if otherName == "player"
        playerWhy = "dead"
      return
    if otherName == "player"
      playerDist = length(other.unit.pos + float3(0.0, 1.4, 0.0) - eye)
    if other.unit.isDelayed
      scanDelay++
      if otherName == "player"
        playerWhy = "delayed"
      return
    if otherName != "player" && !starts_with(otherName, "ally_") && !starts_with(otherName, "enemy_")
      scanName++
      return
    scanSeen++
    let isAir = as_gm(other.unit) == null
    let alerted = eid == wtoffline_ai__attacker && wtoffline_ai__alertTime > 0.0
    let delta = other.unit.pos + float3(0.0, 1.4, 0.0) - eye
    let dist = length(delta)
    if otherName == "player"
      playerDist = dist
      playerWhy = "in"
    // v2.4 hearing radius: inside 100 m an engine is audible with no line of
    // sight at all, so the contact is pre-registered with the native aimer.
    // Registration is not permission to shoot — the aimer still refuses a shot
    // through cover — it only removes the "drove past me and never reacted" case.
    if !isAir && dist <= 100.0
      scanHeard++
      if dist < hearDist
        hearDist = dist
        hearEid = eid
        hearName = otherName
    if wtoffline_ai__antiAir && !isAir && !alerted
      // Gun and radar AA defend themselves inside 300 m instead of standing
      // there while a tank drives past. Missile tiers wait for aircraft — except
      // the gun-missile hybrids (2S6 Tunguska, PGZ-09, LAV-AD …), which carry
      // cannon as well and would otherwise sit silent with the barrels pointed
      // at a tank ten metres away.
      let gunTier = tac__aaClass == 1 || tac__aaClass == 2 || (tac__aaClass == 3 && aaHasGun)
      if !gunTier || dist > 300.0
        if otherName == "player"
          playerWhy = "aa"
        return
    if dist < 0.1 || dist >= (isAir ? airDistance : vision)
      if otherName == "player"
        playerWhy = "far"
      return
    scanNear++
    let direction = delta / dist
    // Within500m the original turret aimer may acquire a ground target behind
    // the hull. This grants no visibility or shot through cover: smoke below
    // and the actual native weapon-mount LOS check remain required to fire.
    let closeTurretTarget = !isAir && dist <= 500.0
    // Document 5.1: the normal search sector is 135 degrees to each side, so
    // only the rear 90 degree cone is blind. Narrowed to a rear 12 degree cone:
    // a crew that cannot notice a tank it just drove past is not a crew.
    if !alerted && !wtoffline_ai__antiAir && !closeTurretTarget && dot(direction, normalize(unit__ref.unit.unitTm[0])) < -0.98
      scanFace++
      if otherName == "player"
        playerWhy = "face"
      return
    // This is the engine's WT smoke-occluder query. Hearing and taking damage
    // can reveal a direction, but cannot make an obscured vehicle visible.
    let targetEye = other.unit.pos + float3(0.0, 1.4, 0.0)
    let audible = !isAir && dist <= 100.0
    if !audible && rayhit_smoke_occluders(eye, targetEye)
      scanSmoke++
      smokeBlocked = true
      if otherName == "player"
        playerWhy = "smoke"
      return
    // The native ground-model aimer tests visibility from each weapon's actual
    // mount. A vehicle-origin ray can start below the terrain or inside armour
    // and discard every target before the aimer receives it.
    if isAir
      airDistance = dist
      airName = otherName
      airEid = eid
      if alerted
        retaliationSelected = true
        targetName = otherName
        targetEid = eid
        nearest = dist
      return
    if eid == wtoffline_ai__target
      currentSeen = true
      currentName = otherName
      currentDistance = dist
    // v2.4 threat ranking. A pure "nearest wins" rule hands the gun to whatever
    // happens to be closest, which is how a bot spends a whole engagement on an
    // empty APC while a live tank flanks it. The engine exposes no kill counter
    // and no killer getter on Unit, so KD cannot be read; these are the signals
    // that can be: proximity, already shooting at us, closing fast, and hull
    // pointing at us.
    // The floor is 12 m, not 40: everything inside 40 m used to collapse to the
    // same score, so a hull 10 m away lost to a teammate 30 m away on a tie.
    var threat = 80.0 / max(dist, 12.0)
    if dist < 25.0
      threat += 3.0
    if alerted
      threat += 6.0
    var relative = other.unit.vel - unit__ref.unit.vel
    relative.y = 0.0
    if dot(relative, direction) < -8.0
      threat += 2.5
    let otherForward = other.unit.unitTm[0]
    let flatForward = float3(otherForward.x, 0.0, otherForward.z)
    if length_sq(flatForward) > 0.01
      if dot(normalize(flatForward), float3(-direction.x, 0.0, -direction.z)) > 0.75
        threat += 2.0
    if !alerted && (retaliationSelected || threat <= bestThreat)
      if otherName == "player"
        playerWhy = "outranked"
      return
    retaliationSelected = alerted
    bestIsAttacker = alerted
    bestThreat = threat
    nearest = dist
    targetName = otherName
    targetEid = eid
    if otherName == "player"
      playerWhy = "pick"
  // Keep the engaged target for a short window so the turret does not
  // oscillate between equidistant contacts. A clearly closer contact still
  // wins, and an actual attacker always breaks the hold.
  if currentSeen && !airEid && !bestIsAttacker && tac__targetHold > 0.0 && targetEid != wtoffline_ai__target
    // 1.25 instead of 1.45: a target has to be a quarter closer before it steals
    // the engagement. Every switch throws away a half-laid gun, and that cost
    // showed up as misses far more than the extra second of holding does.
    if currentDistance <= nearest * 1.25
      targetEid = wtoffline_ai__target
      targetName = currentName
      nearest = currentDistance
  // Refresh the window while the engaged target is still visible. This has to
  // sit outside the change block above, otherwise the window can only ever
  // expire and the turret starts hopping again every six seconds.
  if currentSeen && targetEid == wtoffline_ai__target
    tac__targetHold = 6.0
  // Promote the audible contact when nothing else was picked. Registering it
  // with add_unit_for_target alone gives the native aimer a candidate but no
  // engage order, and a candidate without an order does not turn the turret —
  // that is exactly the "tank ten metres away, never even looked" report.
  if !targetEid && !!hearEid
    targetEid = hearEid
    targetName = hearName
    nearest = hearDist
  // Hearing registration. A contact inside 100 m is handed to the native aimer
  // even when the selection above rejected it (smoke, hull facing, a closer
  // target already picked): the crew knows it is there, the aimer decides
  // whether it can be shot. Without this the vehicle drove past a tank that was
  // three metres away simply because another contact scored higher.
  if !!hearEid && hearEid != targetEid
    let hearUnit = get_unit_by_eid(hearEid)
    if hearUnit != null && hearUnit.isAlive
      add_unit_for_target(*gm, hearUnit)
  tac__scanPoll -= act.dt
  if tac__scanPoll <= 0.0
    tac__scanPoll = 20.0
    print("TACTICORE scan actor={unit__missionName} raw={scanRaw} team={scanTeam} null={scanNull} dead={scanDead} delay={scanDelay} name={scanName} seen={scanSeen} near={scanNear} face={scanFace} smoke={scanSmoke} heard={scanHeard} share={scanShare} vision={vision} pdist={int(playerDist)} pwhy={playerWhy}\n")
  // Squad radio (v2). A teammate that is already engaging is a legitimate cue:
  // the position travels with the radio call, so our crew may turn the turret
  // towards it. No occlusion ray is traced here on purpose — the native aimer
  // still demands its own line of sight before it fires, and a building ray in
  // this filter was what blinded the AI in the earlier field report.
  if targetName.empty() && !wtoffline_ai__antiAir
    var shareEid = INVALID_ENTITY_ID
    query() <| $ [es] (team aka mateTeam : int; unit__ref aka mate : UnitRef;
                        wtoffline_ai__target aka mateTarget : EntityId)
      if mateTeam != selfTeam || mate.unit == null || !mate.unit.isAlive || mate.unit.isDelayed
        return
      if !mateTarget
        return
      let spot = get_unit_by_eid(mateTarget)
      if spot == null || !spot.isAlive || as_gm(spot) == null
        return
      var toSpot = spot.pos - eye
      toSpot.y = 0.0
      let spotDistance = length(toSpot)
      if spotDistance < 0.1 || spotDistance >= vision
        return
      if spotDistance < nearest
        nearest = spotDistance
        shareEid = mateTarget
    if !!shareEid
      let shareUnit = get_unit_by_eid(shareEid)
      if shareUnit != null
        add_unit_for_target(*gm, shareUnit)
        scanShare++
  if targetName.empty() && !airName.empty()
    targetName = airName
    targetEid = airEid
    nearest = airDistance
  if targetName.empty()
    // Keep the original native acquisition active between priority targets.
    // Disabling the aimer here also suppresses native player/AI target discovery.
    if smokeBlocked
      set_unit_attack_type(unit__ref.unit, "dont_aim")
    elif !!wtoffline_ai__target
      set_unit_attack_type(unit__ref.unit, "fire_at_will")
    wtoffline_ai__target = INVALID_ENTITY_ID
    wtoffline_ai__airTarget = INVALID_ENTITY_ID
    return
  if targetEid != wtoffline_ai__target || airEid != wtoffline_ai__airTarget
    using() <| $(var blk : DataBlock)
      add(blk, "object", unit__missionName)
      add(blk, "target", targetName)
      if !airName.empty() && airName != targetName
        add(blk, "target", airName)
      add(blk, "playerAttracted", false)
      call_mission_action("unitAttackTarget", blk)
    // Use the same native aimer target API as the original target-hunter ES.
    // Mission strings alone do not configure separate ground-model aimers.
    let primaryUnit = get_unit_by_eid(targetEid)
    if primaryUnit != null
      add_unit_for_target(*gm, primaryUnit)
    if !!airEid && airEid != targetEid
      let airUnit = get_unit_by_eid(airEid)
      if airUnit != null
        add_unit_for_target(*gm, airUnit)
    // A new engagement starts its own window; the visible-target refresh above
    // keeps renewing it while the contact stays in view.
    tac__targetHold = 6.0
    wtoffline_ai__target = targetEid
    wtoffline_ai__airTarget = airEid
    print("TACTICORE target actor={unit__missionName} primary={targetName} air={airName} aa={wtoffline_ai__antiAir}\n")
    // Ground guns only need the order once per engagement. Re-issuing it every
    // think would reset the aimer, which is the opposite of what a stable lock
    // is for.
    if !wtoffline_ai__antiAir
      set_unit_attack_type(unit__ref.unit, TAC_FIRE_AT_WILL ? "fire_at_will" : "attack_target")
  // Anti-air fire discipline. The trigger is held for a burst and released for a
  // pause decided by the band the target sits in, instead of hosing the sky from
  // the moment anything appears.
  //
  // This must run on every think, not only when the target changes: an aircraft
  // is normally acquired several kilometres out, where the correct order is
  // "track, do not fire". Keyed to the change event, that first order stood for
  // the whole engagement and the AA never pulled the trigger again.
  var fireNow = true
  if wtoffline_ai__antiAir
    let now = act.curTime
    // Ground targets are held under sustained fire; only aircraft follow the
    // burst table.
    let airTargetUnit = !!airEid ? get_unit_by_eid(airEid) : null
    let aaTargetMul = tac_aa_target_mul(airTargetUnit)
    let aaMode = !!airEid ? tac_aa_mode(tac__aaClass, wtoffline_ai__era, nearest, aaTargetMul) : 3
    if aaMode != tac__aaMode
      tac__aaMode = aaMode
      tac__aaBurst = 0.0
      tac__aaRest = 0.0
      print("TACTICORE aa fire actor={unit__missionName} class={tac__aaClass} mode={aaMode} dist={nearest}\n")
    if aaMode == 0
      fireNow = false
    elif aaMode != 3
      let burst = tac_aa_burst_time(aaMode)
      let rest = tac_aa_rest_time(aaMode)
      if tac__aaBurst <= 0.0
        tac__aaBurst = now + burst
      elif tac__aaRest > 0.0
        if now >= tac__aaRest
          tac__aaRest = 0.0
          tac__aaBurst = now + burst
        else
          fireNow = false
      elif now >= tac__aaBurst
        tac__aaRest = now + rest
        fireNow = false
    set_unit_attack_type(unit__ref.unit, fireNow ? "attack_target" : "hold_fire")
  // Ground fire discipline and hull facing (v2.1).
  //
  // 1) The native aimer decides when to shoot, and it was pulling the trigger
  //    while the gun was still elevating — shots landed short. The trigger is
  //    now held until the barrel is within ~1.5 degrees of the target in 3D and
  //    released again once it drifts past ~3 degrees (hysteresis, so it cannot
  //    chatter at the boundary).
  // 2) While already slow and inside 800 m the hull swings onto the target
  //    bearing, which is the only way to speed up laying: turret traverse is a
  //    vehicle stat we cannot change, but hull + turret turn together.
  if !wtoffline_ai__antiAir && !!targetEid && !TAC_FIRE_AT_WILL
    let aimUnit = get_unit_by_eid(targetEid)
    if aimUnit != null
      let barrelDot = wtoffline_ground_barrel_dot(unit__ref.unit, aimUnit)
      let nowGround = act.curTime
      // v2.4: a target behind a wall or a wreck is tracked, never fired at. This
      // is what stops the "swings onto me through a building and dumps a shell"
      // behaviour that gives away the position for nothing.
      let shotBlocked = wtoffline_shot_blocked(unit__ref.unit, aimUnit)
      if shotBlocked
        tac__aaRest = nowGround + 0.4
        set_unit_attack_type(unit__ref.unit, "hold_fire")
      elif !TAC_FIRE_AT_WILL && wtoffline_ai__era < 2 && nearest > 40.0
      // tac__aaRest carries the gate state for ground units (AA uses it as its
      // burst timer; the two never overlap on one vehicle):
      //   > 0  holding fire until this time
      //   < 0  grace period, fire freely until this time (stored negated)
      //     0  idle
      // The barrel gate is skipped in era 2: a stabilised gun is on the target
      // while the hull is still moving, so holding the trigger there only costs
      // the first shot of every engagement. It is also skipped entirely under
      // fire_at_will, where the native aimer owns the decision.
      // The gate only makes sense at range. Inside 40 m a tank has to depress
      // the gun far past its limit to reach a hull centre that is nearly at its
      // own level: the barrel dot never converges, the crew holds fire for ever,
      // and the vehicle sits there tracking the target with the gun at maximum
      // depression. That is the "aims at me, follows me, never shoots" report.
        if tac__aaRest > 0.0
          // A moving target may never settle inside 1.5 degrees, and a silenced
          // tank is far worse than a hasty shot — the r19 build proved that when
          // its gate had no timeout. So the hold expires after 1.2 s and hands
          // the crew a 2.5 s grace window to fire.
          if barrelDot >= 0.99966 || nowGround >= tac__aaRest // cos(1.5 degree)
            tac__aaRest = -(nowGround + 2.5)
            set_unit_attack_type(unit__ref.unit, "attack_target")
        elif tac__aaRest < 0.0
          if nowGround >= -tac__aaRest
            tac__aaRest = 0.0
        elif barrelDot < 0.99863 // cos(3 degree)
          tac__aaRest = nowGround + 1.2
          set_unit_attack_type(unit__ref.unit, "hold_fire")
      // Hull aiming is gone. It was tried in two shapes (continuous, then once
      // per engagement) and both cost more than they bought: a hull that rotates
      // while the gun is laying adds its own yaw to the shot, and the field
      // report is unambiguous — an M1A2 emptied its gun at a stationary target
      // 177 m away and hit nothing. The turret alone now owns the lay.
  // Target registration, second pass. A single add_unit_for_target right at
  // acquisition is sometimes dropped while the native aimer is still
  // initialising — the vehicle then has a target but never turns, which reads as
  // "it saw me and did nothing". Re-assert for the first half second of the
  // engagement (tac__targetHold starts at 6.0), then stop so the aimer can
  // settle.
  if !wtoffline_ai__antiAir && tac__targetHold > 5.5 && !!targetEid && targetEid == wtoffline_ai__target
    let confirmUnit = get_unit_by_eid(targetEid)
    if confirmUnit != null
      add_unit_for_target(*gm, confirmUnit)
  // Gunner table raised across the board: field reports were "aims but misses".
  // The native aimer still decides the shot; this only sets how precisely it
  // is allowed to lay the gun and how often it may fire.
  // v2: curves rebuilt around the new fire/discover distances. Anchors: full
  // accuracy up close, medium-high at the fire distance, low at the discover
  // distance, near zero beyond it. Accuracy is how precisely the aimer may lay
  // the gun, not a hit probability.
  // v2.2 aim tables, raised across the board. The field note was "even when it
  // swings the turret it should sometimes land one": accuracy here is how
  // tightly the aimer may converge, so a bot that inherits a half-laid gun still
  // has a chance instead of grouping into the dirt.
  //
  // v2.3: every band is stretched by 1.5, so full accuracy now starts at 750 m
  // (era 0/1) and 900 m (era 2) instead of 500/600, and the whole falloff moved
  // out with it. The end values are unchanged, so the curve is longer, not
  // steeper — a bot is no better at long range than before, it is simply allowed
  // to converge sooner in the mid band.
  var accuracy = nearest <= 750.0 ? 1.0 : nearest <= 1350.0 ? 0.96 : nearest <= 1800.0 ? 0.86 : nearest <= 2400.0 ? 0.58 : 0.22
  if wtoffline_ai__era == 1
    accuracy = nearest <= 750.0 ? 1.0 : nearest <= 1350.0 ? 0.98 : nearest <= 1800.0 ? 0.92 : nearest <= 2700.0 ? 0.80 : nearest <= 3600.0 ? 0.55 : 0.25
  elif wtoffline_ai__era == 2
    accuracy = nearest <= 900.0 ? 1.0 : nearest <= 1500.0 ? 1.0 : nearest <= 2400.0 ? 0.95 : nearest <= 3600.0 ? 0.85 : nearest <= 4800.0 ? 0.60 : 0.30
  if wtoffline_ai__persona == 1
    accuracy *= 0.75
  elif wtoffline_ai__persona == 2
    accuracy *= 0.95
  if wtoffline_ai__antiAir
    accuracy = wtoffline_ai__persona == 3 ? 0.6 : wtoffline_ai__persona == 1 ? 0.3 : 0.45
  using() <| $(var blk : DataBlock)
    add(blk, "object", unit__missionName)
    add(blk, "accuracy", accuracy)
    // Full native rate for ground guns. 0.8 made the aimer skip shots it could
    // have taken, which is most of why the bots felt slow to engage.
    add(blk, "effShootingRate", wtoffline_ai__antiAir ? 0.45 : 1.0)
    add(blk, "checkVisibilityTarget", true)
    call_mission_action("unitSetProperties", blk)
  // The native ground-model aimer already refuses to fire before the turret is
  // laid on a visible target. The extra "hold_fire until 1 degree" gate was
  // suppressing most engagements, so the native permission stands alone.

[es(tag=server)]
def wtoffline_observe_damage_source_es(evt : EventOnMetaPartDamage;
                                     eid : EntityId;
                                     unit__missionName : string;
                                     unit__ref : UnitRef;
                                     var wtoffline_life__airImpactOffender : EntityId&;
                                     var wtoffline_life__airImpactTime : float&;
                                     var wtoffline_life__airFatalOffender : EntityId&;
                                     var wtoffline_life__airReadyTime : float&;
                                     wtoffline_life__airReadyWindow : float)
  if evt.damage == 0
    return
  if unit__ref.unit != null && as_gm(unit__ref.unit) == null
    let attacker = EntityId(uint(evt.offender))
    if !!attacker && attacker != eid && get_unit_by_eid(attacker) != null
      let now = float(get_app().usefulTotalTime)
      let freshHit = attacker != wtoffline_life__airImpactOffender || now - wtoffline_life__airImpactTime > 0.05
      if freshHit
        createEntity("wtoffline_combat_record") <| $(init)
          init |> set("wtoffline_event__ttl", 2.0)
          init |> set("wtoffline_event__kind", "damage_received")
          init |> set("wtoffline_event__victim", eid)
          init |> set("wtoffline_event__offender", attacker)
      wtoffline_life__airImpactOffender = attacker
      wtoffline_life__airImpactTime = now
      // Unit.isAlive includes native state 1. The original DAS getter
      // isReadyToDie (annotation B618E0/B61AA4 -> B82480) identifies that
      // destruction phase explicitly. Retain only the first exact damage
      // callback in its initial simulation update, never an old ordinary hit.
      if unit__ref.unit.isReadyToDie
        if wtoffline_life__airReadyTime < 0.0
          wtoffline_life__airReadyTime = now
        if !wtoffline_life__airFatalOffender && now >= wtoffline_life__airReadyTime && now - wtoffline_life__airReadyTime <= wtoffline_life__airReadyWindow
          wtoffline_life__airFatalOffender = attacker
          createEntity("wtoffline_combat_record") <| $(init)
            init |> set("wtoffline_event__kind", "fatal_air")
            init |> set("wtoffline_event__victim", eid)
            init |> set("wtoffline_event__offender", attacker)
          print("WTOFFLINE native air destruction owner victim={unit__missionName} eid={eid} offender={attacker} readyToDie=true\n")
  if wtoffline_player_actor(unit__missionName) || starts_with(unit__missionName, "enemy") || starts_with(unit__missionName, "ally")
    let alive = unit__ref.unit != null && unit__ref.unit.isAlive
    let ready = unit__ref.unit != null && unit__ref.unit.isReadyToDie
    if WTOFFLINE_VERBOSE_DAMAGE
      print("WTOFFLINE native meta damage victim={unit__missionName} eid={eid} offender={evt.offender} damage={evt.damage} alive={alive} readyToDie={ready}\n")

// Store one native event's owner, category and name together. The name
// resolver never guesses from an aircraft's current loadout or weapon count.
def wtoffline_store_projectile_metadata(offender : OffenderData const?;
                                       contextUnit : Unit const?;
                                       var owner : EntityId&;
                                       var action : das_string&;
                                       var name : das_string&)
  if offender == null
    return
  static_if typeinfo has_field<dmgInitiatorType>(type<OffenderData>)
    let initiator = int(offender.dmgInitiatorType)
    owner = offender.eid
    name := wtoffline_actual_projectile_name(offender, contextUnit)
    action := initiator == 2 ? "bomb" : initiator == 3 ? "rocket" : initiator == 4 ? "torpedo" : ""

// Plane meta-part notifications contain an EID but no OffenderData. At an
// actual native death, read the native final death record first: instant
// missile kills can bypass severe damage entirely. Every record must match
// the exact confirmed killer EID; none of these lookups assign kill credit.
def wtoffline_capture_native_death_projectile(unit : Unit const?;
                                            expectedOwner : EntityId;
                                            var owner : EntityId&;
                                            var action : das_string&;
                                            var name : das_string&;
                                            var fatal : bool&)
  let finalOffender = wtoffline_native_death_data(unit, expectedOwner)
  if finalOffender != null && !wtoffline_actual_projectile_name(finalOffender, unit).empty()
    wtoffline_store_projectile_metadata(finalOffender, unit, owner, action, name)
    fatal = true
    return
  if fatal && owner == expectedOwner && !string(name).empty()
    return
  let offender = wtoffline_native_severe_data(unit, expectedOwner)
  if offender == null || wtoffline_actual_projectile_name(offender, unit).empty()
    return
  wtoffline_store_projectile_metadata(offender, unit, owner, action, name)
  fatal = true

// Native vehicles do not emit the infantry script's entity-death event.
// Vehicle damage uses OffenderData; infantry's meta-part event is not sufficient.
[es(tag=server)]
def wtoffline_observe_unit_damage_es(evt : EventUnitDamage;
                                   eid : EntityId;
                                   unit__ref : UnitRef;
                                   unit__missionName : string;
                                   unit__className : string;
                                   team : int;
                                   wtoffline_life__burnOffender : EntityId;
                                   wtoffline_life__burning : bool;
                                   wtoffline_life__fatalOffender : EntityId;
                                   var wtoffline_life__pilotFatalOffender : EntityId&;
                                   var wtoffline_life__projectileOwner : EntityId&;
                                   var wtoffline_life__projectileAction : das_string&;
                                   var wtoffline_life__projectileName : das_string&;
                                   var wtoffline_life__projectileFatal : bool&;
                                   var wtoffline_life__alive : bool&;
                                   var wtoffline_life__bombs : int&;
                                   var wtoffline_life__pos : float3&;
                                   wtoffline_life__observed : bool)
  // The fixed-HP transition is authoritative independently of float damage.
  // Original tank_engine_on_damage_es also handles hpFixed == 0 without a
  // positive-float gate. Small projectiles must not lose a real part-HP change.
  let hpDecreased = int(evt.prevHpFixed) > int(evt.hpFixed)
  if wtoffline_combat_unit(unit__className, unit__missionName, unit__ref.unit, team)
    let alive = unit__ref.unit != null && unit__ref.unit.isAlive
    // Qualified native facts only: this is not retained as a last-hit owner.
    // It distinguishes the fixed-HP path and pre-death callback ordering in a
    // user test without assigning a later unrelated death to this projectile.
    if wtoffline_life__alive && ((hpDecreased && (evt.damage <= 0.0 || int(evt.hpFixed) == 0)) || (!alive && wtoffline_life__observed))
      let part = unit__ref.unit != null && evt.partId.valid ? get_part_name(unit__ref.unit.dmData, int(evt.partId.id)) : ""
      let offenderUid = get_int(evt.offender.eid, "uid") ?? -1
      if WTOFFLINE_VERBOSE_DAMAGE
        print("WTOFFLINE native damage transition victim={unit__missionName} eid={eid} offender={evt.offender.eid} offenderUid={offenderUid} damage={evt.damage} damageType={evt.damageTypeId} hpBefore={int(evt.prevHpFixed)} hpAfter={int(evt.hpFixed)} alive={alive} part={part}\n")
    if evt.damage <= 0.0 && !hpDecreased
      return
    if hpDecreased && int(evt.prevHpFixed) > 0 && int(evt.hpFixed) == 0 && !!evt.offender.eid && evt.offender.eid != eid && unit__ref.unit != null && as_gm(unit__ref.unit) == null && evt.partId.valid
      let fatalPart = get_part_name(unit__ref.unit.dmData, int(evt.partId.id))
      if find(fatalPart, "pilot") != -1
        // Pilot death can bypass the native ready-to-die phase entirely.
        // Retain this exact fatal part's owner only for this entity's life.
        wtoffline_life__pilotFatalOffender = evt.offender.eid
    // The native initiator category supplies a weapon icon, never kill credit.
    // Unknown categories stay neutral instead of guessing from the loadout.
    if !!evt.offender.eid && evt.offender.eid != eid && wtoffline_life__alive
      // Only an actual dead-state damage callback is a fatal snapshot here.
      // A critical part/ready-to-die state alone must not choose the kill weapon.
      // Later ordinary hits cannot overwrite an exact fatal-ammunition event.
      if !wtoffline_life__projectileFatal || !alive
        wtoffline_store_projectile_metadata(unsafe(addr(evt.offender)), unit__ref.unit,
          wtoffline_life__projectileOwner, wtoffline_life__projectileAction, wtoffline_life__projectileName)
        wtoffline_life__projectileFatal = !alive
    if unit__ref.unit != null
      // Capture the real world position before publishing this life's death.
      // Later corpse motion/damage must not rewrite the credited snapshot.
      if alive || wtoffline_life__alive
        wtoffline_life__pos = unit__ref.unit.pos
      wtoffline_life__bombs = wtoffline_bomb_count(unit__ref.unit)
    if !!evt.offender.eid && evt.offender.eid != eid
      createEntity("wtoffline_combat_record") <| $(init)
        init |> set("wtoffline_event__kind", "damage_received")
        init |> set("wtoffline_event__victim", eid)
        init |> set("wtoffline_event__offender", evt.offender.eid)
    if alive && int(evt.prevHpFixed) > 0 && int(evt.hpFixed) == 0 && !!evt.offender.eid
      let part = get_part_name(unit__ref.unit.dmData, int(evt.partId.id))
      // Only a real module/crew disabling transition qualifies here. A hit on
      // armour or already-disabled parts is not a new critical contribution.
      if find(part, "gunner") != -1 || find(part, "driver") != -1 || find(part, "commander") != -1 || find(part, "loader") != -1 || find(part, "engine") != -1 || find(part, "transmission") != -1 || find(part, "breech") != -1 || find(part, "barrel") != -1 || find(part, "wing") != -1 || find(part, "rudder") != -1 || find(part, "elevator") != -1
        createEntity("wtoffline_combat_record") <| $(init)
          init |> set("wtoffline_event__kind", "critical")
          init |> set("wtoffline_event__victim", eid)
          init |> set("wtoffline_event__offender", evt.offender.eid)
          init |> set("wtoffline_event__part", part)
    if !alive && wtoffline_life__observed && wtoffline_life__alive
      let owner = !!evt.offender.eid && evt.offender.eid != eid ? evt.offender.eid : wtoffline_life__fatalOffender
      let offender = (!owner || owner == eid) && wtoffline_life__burning && !!wtoffline_life__burnOffender ? wtoffline_life__burnOffender : owner
      // Unknown/self-owned secondary explosions must not consume this life's
      // death bridge before the native fatal-ammunition owner is available.
      if !!offender && offender != eid
        wtoffline_life__alive = false
        broadcast_net_event(EventAnyEntityDied(victim=eid, offender=offender,
          victimTeam=team, offenderTeam=get_int(offender, "team") ?? -1))
        print("WTOFFLINE native fatal damage victim={unit__missionName} eid={eid} offender={offender} offenderUid={get_int(offender, "uid") ?? -1}\n")

// This native command is distinct from EventUnitDamage. Observe its own exact
// fixed-HP/OffenderData facts to diagnose projectiles whose effects arrive before
// Unit.isAlive changes; a disabled part alone does not establish a vehicle kill.
[es(tag=server)]
def wtoffline_observe_part_effect_es(evt : CmdApplyPartDamageEffect;
                                     eid : EntityId;
                                     unit__ref : UnitRef;
                                     unit__missionName : string;
                                     wtoffline_life__alive : bool)
  if !wtoffline_life__alive || int(evt.prevHpFixed) <= int(evt.hpFixed) || int(evt.hpFixed) != 0
    return
  if wtoffline_player_actor(unit__missionName) || starts_with(unit__missionName, "enemy") || starts_with(unit__missionName, "ally")
    let alive = unit__ref.unit != null && unit__ref.unit.isAlive
    let part = unit__ref.unit != null && evt.partId.valid ? get_part_name(unit__ref.unit.dmData, int(evt.partId.id)) : ""
    let offenderUid = get_int(evt.offender.eid, "uid") ?? -1
    if WTOFFLINE_VERBOSE_DAMAGE
      print("WTOFFLINE native part effect victim={unit__missionName} eid={eid} offender={evt.offender.eid} offenderUid={offenderUid} hpBefore={int(evt.prevHpFixed)} hpAfter={int(evt.hpFixed)} alive={alive} part={part} effects={evt.dmEffects}\n")

[es(tag=server)]
def wtoffline_begin_burn_credit_es(evt : EventFireSystemStartBurning;
                                   unit__missionName : string;
                                   var wtoffline_life__burnOffender : EntityId&;
                                   var wtoffline_life__burning : bool&)
  if !!evt.offender.eid
    wtoffline_life__burnOffender = evt.offender.eid
    wtoffline_life__burning = true
    print("WTOFFLINE native burning owner victim={unit__missionName} offender={evt.offender.eid}\n")

[es(tag=server)]
def wtoffline_end_burn_credit_es(evt : EventOnStopBurn;
                                 unit__ref : UnitRef;
                                 var wtoffline_life__burnOffender : EntityId&;
                                 var wtoffline_life__burning : bool&)
  if unit__ref.unit != null && unit__ref.unit.isAlive
    wtoffline_life__burnOffender = INVALID_ENTITY_ID
    wtoffline_life__burning = false

[es(tag=server)]
def wtoffline_ai_track_damage_es(evt : EventUnitDamage;
                                  eid : EntityId;
                                  var unit__ref : UnitRef&;
                                  wtoffline_ai__enabled : bool;
                                  var wtoffline_ai__leftTrackBroken : bool&;
                                  var wtoffline_ai__rightTrackBroken : bool&)
  if !wtoffline_ai__enabled || unit__ref.unit == null || as_gm(unit__ref.unit) == null || !evt.partId.valid
    return
  let part = get_part_name(unit__ref.unit.dmData, int(evt.partId.id))
  if starts_with(part, "track_l")
    wtoffline_ai__leftTrackBroken = int(evt.hpFixed) == 0
  elif starts_with(part, "track_r")
    wtoffline_ai__rightTrackBroken = int(evt.hpFixed) == 0
  if wtoffline_ai__leftTrackBroken && wtoffline_ai__rightTrackBroken
    set_destination_way_point(unit__ref.unit, "HALT", unit__ref.unit.unitTm, 0.0)

// Retain only a native FATAL ammunition event's explicit owner. Ordinary hits
// are not sufficient evidence for delayed death credit.
[es(tag=server)]
def wtoffline_fatal_ammo_fire_es(evt : EventAmmoStowageDoFatalFire;
                                 eid : EntityId;
                                 unit__missionName : string;
                                 var wtoffline_life__fatalOffender : EntityId&;
                                 unit__ref : UnitRef;
                                 wtoffline_life__alive : bool;
                                 var wtoffline_life__projectileOwner : EntityId&;
                                 var wtoffline_life__projectileAction : das_string&;
                                 var wtoffline_life__projectileName : das_string&;
                                 var wtoffline_life__projectileFatal : bool&)
  if !!evt.offender.eid && evt.offender.eid != eid
    wtoffline_life__fatalOffender = evt.offender.eid
    if wtoffline_life__alive
      // This event carries the native fatal-ammunition OffenderData itself.
      // Keep its metadata until death; ordinary later damage is not its cause.
      wtoffline_store_projectile_metadata(unsafe(addr(evt.offender)), unit__ref.unit,
        wtoffline_life__projectileOwner, wtoffline_life__projectileAction, wtoffline_life__projectileName)
      wtoffline_life__projectileFatal = true
  print("WTOFFLINE native fatal ammo fire victim={unit__missionName} offender={evt.offender.eid}\n")

[es(tag=server)]
def wtoffline_fatal_ammo_explosion_es(evt : EventAmmoStowageDoFatalExplosion;
                                      eid : EntityId;
                                      unit__missionName : string;
                                      var wtoffline_life__fatalOffender : EntityId&;
                                      unit__ref : UnitRef;
                                      wtoffline_life__alive : bool;
                                      var wtoffline_life__projectileOwner : EntityId&;
                                      var wtoffline_life__projectileAction : das_string&;
                                      var wtoffline_life__projectileName : das_string&;
                                      var wtoffline_life__projectileFatal : bool&)
  if !!evt.offender.eid && evt.offender.eid != eid
    wtoffline_life__fatalOffender = evt.offender.eid
    if wtoffline_life__alive
      // This event carries the native fatal-ammunition OffenderData itself.
      // Keep its metadata until death; ordinary later damage is not its cause.
      wtoffline_store_projectile_metadata(unsafe(addr(evt.offender)), unit__ref.unit,
        wtoffline_life__projectileOwner, wtoffline_life__projectileAction, wtoffline_life__projectileName)
      wtoffline_life__projectileFatal = true
  print("WTOFFLINE native fatal ammo explosion victim={unit__missionName} offender={evt.offender.eid}\n")

// The original death notification carries a native, generation-checked killer
// even when the generic damage callback arrived before the dead state became
// visible. Only latch that exact death's owner into the existing life record.
[es(tag=server)]
def wtoffline_observe_native_death_owner_es(evt : EventOnUnitDead;
                                           eid : EntityId;
                                           unit__ref : UnitRef;
                                           unit__className : string;
                                           unit__missionName : string;
                                           team : int;
                                           wtoffline_life__alive : bool;
                                           wtoffline_life__observed : bool;
                                           var wtoffline_life__fatalOffender : EntityId&;
                                           var wtoffline_life__projectileOwner : EntityId&;
                                           var wtoffline_life__projectileAction : das_string&;
                                           var wtoffline_life__projectileName : das_string&;
                                           var wtoffline_life__projectileFatal : bool&)
  if !wtoffline_life__observed || !wtoffline_life__alive || !evt.killer_eid || evt.killer_eid == eid
    return
  if !wtoffline_combat_unit(unit__className, unit__missionName, unit__ref.unit, team)
    return
  if !wtoffline_life__fatalOffender || wtoffline_life__fatalOffender == eid
    wtoffline_life__fatalOffender = evt.killer_eid
    print("WTOFFLINE native death notification victim={unit__missionName} eid={eid} offender={evt.killer_eid}\n")
  wtoffline_capture_native_death_projectile(unit__ref.unit, evt.killer_eid,
    wtoffline_life__projectileOwner, wtoffline_life__projectileAction,
    wtoffline_life__projectileName, wtoffline_life__projectileFatal)

// Bomb-base proxies start delayed at authoring pivots. Export only actual
// awake target positions so sortie plans cannot attack an inactive placeholder.
[es(tag=server, no_order)]
def wtoffline_air_bomb_objective_es(act : UpdateStageInfoAct;
                                   unit__ref : UnitRef;
                                   unit__missionName : string;
                                   var wtoffline_objective__active : bool&;
                                   var wtoffline_objective__pos : float3&;
                                   var wtoffline_objective__poll : float&)
  if !ends_with(unit__missionName, "_bomb_target") && !ends_with(unit__missionName, "_bomb_target_0")
    return
  wtoffline_objective__poll -= act.dt
  if wtoffline_objective__poll > 0.0
    return
  wtoffline_objective__poll = 0.5
  wtoffline_objective__active = unit__ref.unit != null && unit__ref.unit.isAlive && !unit__ref.unit.isDelayed
  if wtoffline_objective__active
    wtoffline_objective__pos = unit__ref.unit.pos

// Observe actual UnitRef life and native fatal event/killerEid ownership.
[es(tag=server, after=wtoffline_ai_air_response_es)]
def wtoffline_air_terrain_safety_es(act : UpdateStageInfoAct;
                                  unit__ref : UnitRef;
                                  unit__missionName : string;
                                  team : int;
                                  wtoffline_ai__airSafetyEnabled : bool;
                                  wtoffline_ai__groundAir : bool;
                                  var wtoffline_ai__casResume : bool&;
                                  wtoffline_ai__airHelicopter : bool;
                                  wtoffline_ai__airAttackTarget : string;
                                  wtoffline_ai__airZoneBomber : bool;
                                  wtoffline_ai__airBombRunReady : bool;
                                  wtoffline_ai__airBombAltitude : float;
                                  wtoffline_ai__airBvr : bool;
                                  wtoffline_ai__airBvrAltitude : float;
                                  var wtoffline_ai__airBvrGround : float&;
                                  wtoffline_ai__airFlightTarget : string;
                                  var wtoffline_ai__airSafetyPoll : float&;
                                  var wtoffline_ai__airSafetyHeight : float&;
                                  var wtoffline_ai__airSafetyClearTime : float&;
                                  var wtoffline_ai__airAvoiding : bool&)
  if !wtoffline_ai__airSafetyEnabled || unit__ref.unit == null || !unit__ref.unit.isAlive || unit__ref.unit.isDelayed || as_gm(unit__ref.unit) != null
    wtoffline_ai__airAvoiding = false
    return
  wtoffline_ai__airSafetyPoll -= act.dt
  if wtoffline_ai__airSafetyPoll > 0.0
    return
  wtoffline_ai__airSafetyPoll = 0.5
  let pos = unit__ref.unit.pos
  let velocity = unit__ref.unit.vel
  let warningClearance = wtoffline_ai__groundAir ? (wtoffline_ai__airHelicopter ? 25.0 : 120.0) : wtoffline_ai__airHelicopter ? 65.0 : 300.0
  let safeClearance = wtoffline_ai__groundAir ? (wtoffline_ai__airHelicopter ? 70.0 : 350.0) : wtoffline_ai__airHelicopter ? 150.0 : 650.0
  var floorHeight = -100000.0
  var minimumClearance = 1000000.0
  var groundHeight = -100000.0
  // Look along the actual flight path, including descent, rather than the
  // nose axis. Fast jets can cross the old 1500m horizon in only seconds.
  for sample in fixed_array(0.0, 4.0, 8.0, 12.0, 20.0)
    // A twenty-second straight extrapolation treats every deliberate attack
    // dive as a crash, continually interrupting the pilot far above the target.
    // GroundRB retains a real five-second collision corridor; AirRB is unchanged.
    let seconds = wtoffline_ai__groundAir ? sample * 0.25 : sample
    let predicted = pos + velocity * seconds
    // Start above the highest terrain, not inside a mountain rising more than
    // 2km above a low-flying jet. Terrain-only long traces stay inexpensive.
    let origin = predicted + float3(0.0, 20000.0, 0.0)
    var traceDistance = 60000.0
    if tracedown_normalized(origin, traceDistance, ETF_LMESH | ETF_HEIGHTMAP)
      var terrain = origin.y - traceDistance
      // Long-range high-altitude samples need the terrain surface, not every
      // city building/RI. Only query structures where the actual projected
      // clearance can intersect them, in a bounded local vertical segment.
      if predicted.y - terrain < 1000.0
        let structureOrigin = float3(predicted.x, terrain + 1500.0, predicted.z)
        var structureDistance = 1500.0
        if tracedown_normalized(structureOrigin, structureDistance, ETF_RI | ETF_RI_PHYS | ETF_STRUCTURES)
          terrain = max(terrain, structureOrigin.y - structureDistance)
      if seconds == 0.0
        groundHeight = terrain
      minimumClearance = min(minimumClearance, predicted.y - terrain)
      floorHeight = max(floorHeight, terrain + safeClearance - min(0.0, velocity.y * seconds))
  // Only intervene for a real projected collision risk. A 650m warning band
  // used as a hard threshold continuously replaced combat/lock tasks.
  if wtoffline_ai__airAvoiding && minimumClearance >= safeClearance
    wtoffline_ai__airSafetyClearTime += 0.5
  else
    wtoffline_ai__airSafetyClearTime = 0.0
  // Do not alternate attack/climb orders every other poll at a ridge edge.
  // Keep a real avoidance manoeuvre until the complete flight corridor has
  // remained clear for three seconds, not merely one350m sample.
  let avoid = wtoffline_ai__airAvoiding ? wtoffline_ai__airSafetyClearTime < 3.0 : minimumClearance < warningClearance
  // Radar height is actual height above local terrain. Convert the requested
  // BVR AGL band to world Y only at the native movement API boundary.
  let bvrHeightChanged = wtoffline_ai__airBvr && groundHeight > -99999.0 && abs(groundHeight - wtoffline_ai__airBvrGround) > 300.0
  if !avoid && !wtoffline_ai__airAvoiding && !bvrHeightChanged
    return
  if avoid && wtoffline_ai__airAvoiding && floorHeight <= wtoffline_ai__airSafetyHeight + (wtoffline_ai__airHelicopter ? 30.0 : 250.0)
    return
  wtoffline_ai__airSafetyHeight = floorHeight
  using() <| $(var properties : DataBlock)
    add(properties, "object", unit__missionName)
    // A terrain manoeuvre must not disable radar acquisition or leave the
    // pilot in hold-fire after a later mission order replaces its climb.
    add(properties, "targetAir", !wtoffline_ai__airZoneBomber)
    add(properties, "checkVisibilityTarget", !wtoffline_ai__airZoneBomber)
    add(properties, "useAuxWeapon", true)
    add(properties, "attack_type", avoid && wtoffline_ai__groundAir ? "hold_fire" : "fire_at_will")
    call_mission_action("unitSetProperties", properties)
  using() <| $(var move : DataBlock)
    add(move, "object", unit__missionName)
    add(move, "target", !wtoffline_ai__airFlightTarget.empty() ? wtoffline_ai__airFlightTarget : "battle_center")
    add(move, "follow_target", false)
    add(move, "shouldKeepFormation", false)
    add(move, "afterburner", !wtoffline_ai__airHelicopter)
    if avoid
      add(move, "fastClimb", true)
      add(move, "altRange", wtoffline_ai__airHelicopter ? float2(floorHeight + 30.0, floorHeight + 100.0) : float2(floorHeight + 200.0, floorHeight + 600.0))
    elif wtoffline_ai__groundAir
      add(move, "altRange", wtoffline_ai__airHelicopter ? float2(groundHeight + 180.0, groundHeight + 300.0) : float2(groundHeight + 850.0, groundHeight + 1500.0))
    elif wtoffline_ai__airBvr
      let radarAltitude = clamp(wtoffline_ai__airBvrAltitude, 8500.0, 9500.0)
      add(move, "fastClimb", true)
      add(move, "altRange", float2(groundHeight + radarAltitude - 500.0, groundHeight + radarAltitude + 500.0))
      wtoffline_ai__airBvrGround = groundHeight
    elif wtoffline_ai__airZoneBomber
      add(move, "fastClimb", true)
      add(move, "altRange", float2(wtoffline_ai__airBombAltitude - 100.0, wtoffline_ai__airBombAltitude + 100.0))
    call_mission_action("unitMoveTo", move)
  if !wtoffline_ai__groundAir && (!wtoffline_ai__airZoneBomber || wtoffline_ai__airBombRunReady)
    using() <| $(var attack : DataBlock)
      add(attack, "object", unit__missionName)
      add(attack, "target", !wtoffline_ai__airAttackTarget.empty() ? wtoffline_ai__airAttackTarget : team == 1 ? "bot_air_targets_enemy" : "bot_air_targets_ally")
      add(attack, "playerAttracted", false)
      add(attack, "resetObjectToFollow", !avoid && !wtoffline_ai__airBvr && !wtoffline_ai__airZoneBomber)
      if wtoffline_ai__airZoneBomber
        add(attack, "weaponType", "bombs")
        add(attack, "attackNumMax", 2)
        add(attack, "fireRandom", true)
      add(attack, "targetDistMax", wtoffline_ai__airZoneBomber ? 10000.0 : 40000.0)
      call_mission_action("unitAttackTarget", attack)
  using() <| $(var permissions : DataBlock)
    add(permissions, "object", unit__missionName)
    add(permissions, "useAuxWeapon", true)
    add(permissions, "attack_type", avoid && wtoffline_ai__groundAir ? "hold_fire" : "fire_at_will")
    call_mission_action("unitSetProperties", permissions)
  if avoid != wtoffline_ai__airAvoiding
    print("WTOFFLINE AI terrain safety actor={unit__missionName} climbing={avoid} radarHeight={pos.y - groundHeight} clearanceRequired={floorHeight - groundHeight}\n")
  wtoffline_ai__airAvoiding = avoid
  if wtoffline_ai__groundAir
    // The climb/move task can displace an unchanged target's attack task.
    wtoffline_ai__casResume = true

// Stable actual entity targets for GroundRB aircraft. Mission-start squads
// are not used after members change from ground vehicles into aircraft.
def wtoffline_cas_visible(observer : Unit const?; target : Unit const?; maximum : float) : bool
  if observer == null || target == null || !target.isAlive || target.isDelayed
    return false
  let eye = observer.pos + float3(0.0, 2.0, 0.0)
  let end = target.pos + float3(0.0, 1.5, 0.0)
  let delta = end - eye
  let distance = length(delta)
  if distance < 10.0 || distance > maximum
    return false
  if rayhit_smoke_occluders(eye, end)
    return false
  let direction = delta / distance
  return !rayhit_normalized(eye, direction, max(0.0, distance - 8.0), ETF_LMESH | ETF_HEIGHTMAP | ETF_RI | ETF_RI_PHYS | ETF_STRUCTURES, -1)

[es(tag=server, after=wtoffline_air_terrain_safety_es)]
def wtoffline_ground_cas_es(act : UpdateStageInfoAct;
                           var unit__ref : UnitRef&; unit__missionName : string; team : int;
                           wtoffline_ai__groundAir : bool; wtoffline_ai__groundAttack : bool;
                           wtoffline_ai__airHelicopter : bool; wtoffline_ai__airAvoiding : bool;
                           wtoffline_ai__era : int;
                           wtoffline_ai__airFlightTarget : string;
                           wtoffline_ai__airFollowTarget : bool;
                           var wtoffline_ai__casPoll : float&;
                           var wtoffline_ai__casTarget : EntityId&;
                           var wtoffline_ai__casWeapon : das_string&;
                           var wtoffline_ai__casResume : bool&;
                           var wtoffline_ai__casTaskAge : float&;
                           var wtoffline_ai__casTargetIsAir : bool&;
                           var wtoffline_ai__airAttackTarget : das_string&)
  if !wtoffline_ai__groundAir
    return
  if unit__ref.unit == null || !unit__ref.unit.isAlive || unit__ref.unit.isDelayed || as_gm(unit__ref.unit) != null
    return
  wtoffline_ai__casTaskAge += act.dt
  if wtoffline_ai__airAvoiding
    wtoffline_ai__casResume = true
    return
  wtoffline_ai__casPoll -= act.dt
  if wtoffline_ai__casPoll > 0.0
    return
  wtoffline_ai__casPoll = 1.0
  let fmw = as_fmw(unit__ref.unit)
  if fmw == null
    return
  var rockets = 0
  for group in fixed_array(WeaponTriggerGroups.TRIGGER_GROUP_ROCKETS, WeaponTriggerGroups.TRIGGER_GROUP_ROCKETS_SECONDARY, WeaponTriggerGroups.TRIGGER_GROUP_ROCKETS_TERTIARY)
    rockets += wtoffline_air_group_ammo(unit__ref.unit, group)
  var guns = 0
  for group in fixed_array(WeaponTriggerGroups.TRIGGER_GROUP_PRIMARY, WeaponTriggerGroups.TRIGGER_GROUP_SECONDARY, WeaponTriggerGroups.TRIGGER_GROUP_MACHINE_GUN)
    guns += wtoffline_air_group_ammo(unit__ref.unit, group)
  let bombs = wtoffline_bomb_count(unit__ref.unit)
  let allowGround = wtoffline_ai__groundAttack || bombs > 0 || guns > 0 || (wtoffline_ai__airHelicopter && rockets > 0)
  let maximumGround = wtoffline_ai__airHelicopter ? 8000.0 : 12000.0
  let maximumAir = wtoffline_ai__era >= 2 ? 16000.0 : 6000.0
  var groundTarget = INVALID_ENTITY_ID
  var groundName = ""
  var groundScore = maximumGround
  var airTarget = INVALID_ENTITY_ID
  var airName = ""
  var airDistance = maximumAir
  var airScore = maximumAir
  let acquired = get_unit_target(unit__ref.unit)
  // Same aliasing trap as in perception: capture our own team first.
  let selfTeam = team
  query() <| $ [es] (eid : EntityId; unit__ref aka other : UnitRef;
                      unit__missionName aka otherName : string; team aka otherTeam : int)
    if otherTeam == selfTeam || otherTeam <= 0 || other.unit == null
      return
    if !wtoffline_player_actor(otherName) && !starts_with(otherName, "ally_") && !starts_with(otherName, "enemy_")
      return
    let distance = length(other.unit.pos - unit__ref.unit.pos)
    if as_gm(other.unit) != null
      if !allowGround || !wtoffline_cas_visible(unit__ref.unit, other.unit, maximumGround)
        return
      // Preserve a real visible guided-missile target until lost/dead.
      let score = eid == wtoffline_ai__casTarget ? -1.0 : distance
      if score < groundScore
        groundTarget = eid
        groundName = otherName
        groundScore = score
    elif as_fmw(other.unit) != null
      if !wtoffline_cas_visible(unit__ref.unit, other.unit, maximumAir)
        return
      let score = distance * (eid == wtoffline_ai__casTarget || (acquired != null && acquired.eid == eid) ? 0.65 : 1.0)
      if score < airScore
        airTarget = eid
        airName = otherName
        airDistance = distance
        airScore = score
  // Interceptors pursue real aircraft; strike sorties defend against a close
  // air threat rather than ignoring it for a tank. Native sensors, suitability
  // and seeker locks still decide whether a weapon can actually fire.
  let engageAir = !!airTarget && (!wtoffline_ai__groundAttack || !groundTarget || airDistance < 3500.0)
  let selected = engageAir ? airTarget : groundTarget
  let targetName = engageAir ? airName : groundName
  if !selected
    if !!wtoffline_ai__casTarget
      using() <| $(var patrol : DataBlock)
        add(patrol, "object", unit__missionName)
        add(patrol, "target", !wtoffline_ai__airFlightTarget.empty() ? wtoffline_ai__airFlightTarget : "battle_center")
        add(patrol, "follow_target", wtoffline_ai__airFollowTarget)
        add(patrol, "shouldKeepFormation", false)
        add(patrol, "afterburner", !wtoffline_ai__airHelicopter)
        call_mission_action("unitMoveTo", patrol)
    wtoffline_ai__casTarget = INVALID_ENTITY_ID
    wtoffline_ai__casWeapon := ""
    wtoffline_ai__airAttackTarget := ""
    return
  let target = get_unit_by_eid(selected)
  if target == null
    return
  // AAMs share rocket triggers. Waiting for every rocket to be exhausted can
  // prevent bombing forever while unused AAMs remain. Release the carried
  // bombs first on a ground pass, then let the native pilot use compatible
  // guided/unguided rockets and guns. No scripted firing/damage is performed.
  let weapon = engageAir ? "all" : bombs > 0 ? "bombs" : rockets > 0 ? "all" : "guns"
  let nativeTargetLost = acquired == null || acquired.eid != selected
  let retry = nativeTargetLost && wtoffline_ai__casTaskAge >= 12.0
  if selected == wtoffline_ai__casTarget && weapon == wtoffline_ai__casWeapon && !wtoffline_ai__casResume && !retry
    return
  wtoffline_ai__casTarget = selected
  wtoffline_ai__casWeapon := weapon
  wtoffline_ai__casTargetIsAir = engageAir
  wtoffline_ai__casResume = false
  wtoffline_ai__casTaskAge = 0.0
  wtoffline_ai__airAttackTarget := targetName
  // Same original sensor-power API used by the accepted AirRB pilot bridge.
  // GroundRB replacements do not pass through that mode's resource director.
  *unit__ref.unit |> changeSensorPowerModeByCond(false)
  using() <| $(var properties : DataBlock)
    add(properties, "object", unit__missionName)
    add(properties, "useAuxWeapon", true)
    add(properties, "checkVisibilityTarget", true)
    add(properties, "targetAir", engageAir)
    add(properties, "targetGnd", !engageAir)
    add(properties, "attack_type", "fire_at_will")
    call_mission_action("unitSetProperties", properties)
  using() <| $(var attack : DataBlock)
    add(attack, "object", unit__missionName)
    add(attack, "target", targetName)
    add(attack, "weaponType", weapon)
    add(attack, "targetDistMax", engageAir ? maximumAir : maximumGround)
    add(attack, "resetObjectToFollow", true)
    add(attack, "playerAttracted", false)
    if !engageAir
      add(attack, "attackAltRange", float2(target.pos.y + (wtoffline_ai__airHelicopter ? 20.0 : 80.0), target.pos.y + 2500.0))
    call_mission_action("unitAttackTarget", attack)
  print("WTOFFLINE GroundRB air combat actor={unit__missionName} target={targetName} air={engageAir} weapon={weapon} bombs={bombs} rockets={rockets} guns={guns} retry={retry}\n")

[es(tag=server, no_order)]
def wtoffline_player_air_health_es(act : UpdateStageInfoAct;
                                  unit__ref : UnitRef;
                                  unit__missionName : string;
                                  var wtoffline_life__airHealth : int&;
                                  var wtoffline_life__airHealthPoll : float&)
  if !wtoffline_player_actor(unit__missionName) || unit__ref.unit == null || !unit__ref.unit.isAlive || unit__ref.unit.isDelayed || as_gm(unit__ref.unit) != null
    wtoffline_life__airHealth = -1
    return
  wtoffline_life__airHealthPoll -= act.dt
  if wtoffline_life__airHealthPoll > 0.0
    return
  wtoffline_life__airHealthPoll = 0.25
  var checked = 0
  var damaged = false
  let count = get_damage_part_props_count(unit__ref.unit.dmData)
  for part in range(count)
    assume props = get_damage_part_props(unit__ref.unit.dmData, part)
    if !props.enabled
      continue
    checked++
    if int(props.relHpFixed) < 65535
      damaged = true
  // Only a completely healthy, sampled actual player unit rejects a warning.
  // Unknown state or any genuine damage keeps the original native message.
  wtoffline_life__airHealth = checked > 0 ? (damaged ? 1 : 0) : -1

[es(tag=server, no_order)]
def wtoffline_air_ammunition_es(act : UpdateStageInfoAct;
                               unit__ref : UnitRef;
                               unit__missionName : string;
                               var wtoffline_life__nativeId : int&;
                               var wtoffline_life__ammoPoll : float&;
                               var wtoffline_life__ammoDiagnosed : bool&;
                               var wtoffline_life__combatAmmo : int&;
                               var wtoffline_life__airRocketAmmo : int&)
  if unit__ref.unit == null || !unit__ref.unit.isAlive || unit__ref.unit.isDelayed || as_gm(unit__ref.unit) != null
    return
  wtoffline_life__nativeId = int(unit__ref.unit.id)
  if !starts_with(unit__missionName, "enemy_") && !starts_with(unit__missionName, "ally_")
    return
  wtoffline_life__ammoPoll -= act.dt
  if wtoffline_life__ammoPoll > 0.0
    return
  wtoffline_life__ammoPoll = 1.0
  // Use actual aircraft triggers. The old ground/ship trigger-group lookup
  // counted unrelated stores and could keep BVR sorties alive after AAMs ran out.
  let count = wtoffline_air_combat_ammo(unit__ref.unit)
  let rockets = wtoffline_air_group_ammo(unit__ref.unit, WeaponTriggerGroups.TRIGGER_GROUP_ROCKETS_SECONDARY)
  wtoffline_life__combatAmmo = count
  wtoffline_life__airRocketAmmo = rockets
  if !wtoffline_life__ammoDiagnosed
    wtoffline_life__ammoDiagnosed = true
    print("WTOFFLINE native air inventory actor={unit__missionName} allCombat={count} rocketGroups={rockets}\n")

[es(tag=server)]
def wtoffline_vehicle_life_es(act : UpdateStageInfoAct;
                             eid : EntityId;
                             unit__ref : UnitRef;
                             unit__missionName : string;
                             unit__className : string;
                             var killerEid : EntityId&;
                             var wtoffline_life__airImpactOffender : EntityId&;
                             var wtoffline_life__airImpactTime : float&;
                             var wtoffline_life__airDeathTime : float&;
                             var wtoffline_life__airFatalOffender : EntityId&;
                             var wtoffline_life__pilotFatalOffender : EntityId&;
                             var wtoffline_life__airReadyTime : float&;
                             var wtoffline_life__airReadyWindow : float&;
                             var wtoffline_life__fatalOffender : EntityId&;
                             var wtoffline_life__burnOffender : EntityId&;
                             var wtoffline_life__burning : bool&;
                             var wtoffline_life__projectileOwner : EntityId&;
                             var wtoffline_life__projectileAction : das_string&;
                             var wtoffline_life__projectileName : das_string&;
                             var wtoffline_life__projectileFatal : bool&;
                             var wtoffline_life__bombs : int&;
                             var wtoffline_life__pos : float3&;
                             team : int;
                             var wtoffline_life__delayed : bool&;
                             var wtoffline_life__readyToDie : bool&;
                             var wtoffline_life__alive : bool&;
                             var wtoffline_life__observed : bool&)
  if unit__ref.unit == null
    return
  wtoffline_life__delayed = unit__ref.unit.isDelayed
  wtoffline_life__readyToDie = unit__ref.unit.isReadyToDie
  if !wtoffline_combat_unit(unit__className, unit__missionName, unit__ref.unit, team)
    return
  let alive = unit__ref.unit.isAlive
  if alive || wtoffline_life__alive
    wtoffline_life__pos = unit__ref.unit.pos
  wtoffline_life__bombs = wtoffline_bomb_count(unit__ref.unit)
  if alive
    wtoffline_life__airDeathTime = -1.0
    if !wtoffline_life__alive || !wtoffline_life__observed
      // changeUnit can retain the prior life's killerEid. A new living sortie
      // must not inherit that death's attacker or override its next fatal hit.
      killerEid = INVALID_ENTITY_ID
      wtoffline_life__airImpactOffender = INVALID_ENTITY_ID
      wtoffline_life__airImpactTime = -100.0
      wtoffline_life__airFatalOffender = INVALID_ENTITY_ID
      wtoffline_life__pilotFatalOffender = INVALID_ENTITY_ID
      wtoffline_life__airReadyTime = -1.0
      wtoffline_life__airReadyWindow = max(0.05, act.dt * 2.0)
      wtoffline_life__fatalOffender = INVALID_ENTITY_ID
      wtoffline_life__burnOffender = INVALID_ENTITY_ID
      wtoffline_life__burning = false
      // changeUnit may reuse this ECS entity; no projectile can cross lives.
      wtoffline_life__projectileOwner = INVALID_ENTITY_ID
      wtoffline_life__projectileAction := ""
      wtoffline_life__projectileName := ""
      wtoffline_life__projectileFatal = false
    if as_gm(unit__ref.unit) == null && unit__ref.unit.isReadyToDie
      if wtoffline_life__airReadyTime < 0.0
        wtoffline_life__airReadyTime = float(get_app().usefulTotalTime)
        wtoffline_life__airReadyWindow = max(0.05, act.dt * 2.0)
    else
      // Actual recovery to living state 0 invalidates the destruction phase.
      // It must not lend its attacker to a later independent death.
      if !!wtoffline_life__airFatalOffender
        print("WTOFFLINE native air destruction owner cleared victim={unit__missionName} eid={eid} recovered=true\n")
      wtoffline_life__airFatalOffender = INVALID_ENTITY_ID
      wtoffline_life__airReadyTime = -1.0
      wtoffline_life__airReadyWindow = max(0.05, act.dt * 2.0)
    wtoffline_life__alive = true
    wtoffline_life__observed = true
  elif wtoffline_life__observed && wtoffline_life__alive
    var fatalOwner = !!killerEid && killerEid != eid ? killerEid : wtoffline_life__fatalOffender
    let aircraft = as_gm(unit__ref.unit) == null
    let now = float(get_app().usefulTotalTime)
    if wtoffline_life__airDeathTime < 0.0
      wtoffline_life__airDeathTime = now
    // An ownerless ground death also needs time for the native unicast death
    // notification. Known ground kills still publish on their existing path.
    if (aircraft || !fatalOwner || fatalOwner == eid) && now - wtoffline_life__airDeathTime < 0.2
      return
    if aircraft
      // A native ready-to-die aircraft can remain isAlive for several seconds.
      // Its qualified destruction-phase owner survives until this exact ECS
      // entity actually dies, while native killer/ammunition ownership wins.
      if (!fatalOwner || fatalOwner == eid) && !!wtoffline_life__airFatalOffender
        fatalOwner = wtoffline_life__airFatalOffender
      if (!fatalOwner || fatalOwner == eid) && !!wtoffline_life__pilotFatalOffender
        fatalOwner = wtoffline_life__pilotFatalOffender
    // Aircraft expose the fatal impact offender through the meta-part callback.
    // Only bridge an impact in the same simulation update, never an old hit.
    if (!fatalOwner || fatalOwner == eid) && !!wtoffline_life__airImpactOffender && wtoffline_life__airImpactOffender != eid && as_gm(unit__ref.unit) == null && abs(wtoffline_life__airDeathTime - wtoffline_life__airImpactTime) <= max(0.05, act.dt * 2.0)
      fatalOwner = wtoffline_life__airImpactOffender
    if !fatalOwner || fatalOwner == eid
      let severe = wtoffline_native_severe_owner(unit__ref.unit)
      if !!severe && severe != eid
        fatalOwner = severe
    wtoffline_life__alive = false
    let offender = (!fatalOwner || fatalOwner == eid) && wtoffline_life__burning && !!wtoffline_life__burnOffender ? wtoffline_life__burnOffender : fatalOwner
    wtoffline_capture_native_death_projectile(unit__ref.unit, offender,
      wtoffline_life__projectileOwner, wtoffline_life__projectileAction,
      wtoffline_life__projectileName, wtoffline_life__projectileFatal)
    broadcast_net_event(EventAnyEntityDied(victim=eid, offender=offender,
      victimTeam=team, offenderTeam=get_int(offender, "team") ?? -1))
    print("WTOFFLINE native vehicle died {unit__missionName} offender={offender} eid={eid} killerEid={killerEid} fatalOwner={wtoffline_life__fatalOffender} airFatalOwner={wtoffline_life__airFatalOffender} burning={wtoffline_life__burning} burnOwner={wtoffline_life__burnOffender}\n")

[es(tag=server)]
def wtoffline_capture_credit_es(evt : EventZoneCaptured)
  if evt.army == 0u || evt.army == evt.wasArmy
    return
  // These are the actual native areas in the current shipped domination map.
  // Membership is tested by the engine, not by distance from the point marker.
  for index in range(0, 3)
    let area = "capture_{index}"
    if evt.areaId != get_area_id(area)
      continue
    var participants : array<EntityId>
    query() <| $ [es] (eid : EntityId; unit__missionName : string;
                        unit__ref : UnitRef; transform : float3x4; team : int)
      var footprint = transform[3]
      footprint.y = get_area_center_by_name(area).y
      if team == int(evt.army) && unit__ref.unit != null && unit__ref.unit.isAlive && is_in_mission_area(footprint, area)
        if wtoffline_player_actor(unit__missionName) || starts_with(unit__missionName, "ally") || starts_with(unit__missionName, "enemy")
          participants |> push(eid)
    for participant in participants
      createEntity("wtoffline_combat_record") <| $(init)
        init |> set("wtoffline_event__kind", "capture")
        init |> set("wtoffline_event__victim", participant)
        init |> set("wtoffline_event__offender", participant)
        init |> set("wtoffline_event__part", area)
        init |> set("wtoffline_event__participants", length(participants))
    print("WTOFFLINE native capture completed area={area} army={evt.army} participants={length(participants)}\n")

[es(tag=server, no_order)]
def wtoffline_expire_combat_record_es(act : UpdateStageInfoAct;
                                      eid : EntityId;
                                      var wtoffline_event__ttl : float&)
  wtoffline_event__ttl -= act.dt
  if wtoffline_event__ttl <= 0.0
    destroyEntity(eid)

// Original maps use their own capture-area names. Keep the same physical native
// membership test and credit bridge instead of duplicating visible capture zones.
[es(tag=server, no_order)]
def wtoffline_capture_occupants_audit_es(act : UpdateStageInfoAct;
                                        wtoffline_map__capture0 : string;
                                        wtoffline_map__capture1 : string;
                                        wtoffline_map__capture2 : string;
                                        var wtoffline_map__auditPoll : float&)
  wtoffline_map__auditPoll -= act.dt
  if wtoffline_map__auditPoll > 0.0
    return
  wtoffline_map__auditPoll = 5.0
  for index in range(0, 3)
    let area = index == 0 ? wtoffline_map__capture0 : index == 1 ? wtoffline_map__capture1 : wtoffline_map__capture2
    if area.empty()
      continue
    var playerInside = false
    query() <| $ [es] (unit__missionName : string; unit__ref : UnitRef)
      if !wtoffline_player_actor(unit__missionName) || unit__ref.unit == null || !unit__ref.unit.isAlive || unit__ref.unit.isDelayed
        return
      var p = unit__ref.unit.pos
      p.y = get_area_center_by_name(area).y
      if is_in_mission_area(p, area)
        playerInside = true
    if !playerInside
      continue
    query() <| $ [es] (unit__missionName : string; unit__ref : UnitRef; team : int)
      if unit__ref.unit == null || unit__ref.unit.isDelayed
        return
      var p = unit__ref.unit.pos
      p.y = get_area_center_by_name(area).y
      if is_in_mission_area(p, area)
        let alive = unit__ref.unit.isAlive
        let ground = as_gm(unit__ref.unit) != null
        print("WTOFFLINE capture occupants area={area} actor={unit__missionName} team={team} alive={alive} ground={ground} pos={unit__ref.unit.pos}\n")

[es(tag=server)]
def wtoffline_original_map_capture_es(evt : EventZoneCaptured;
                                      wtoffline_map__capture0 : string;
                                      wtoffline_map__capture1 : string;
                                      wtoffline_map__capture2 : string)
  if evt.army == 0u || evt.army == evt.wasArmy
    return
  for index in range(0, 3)
    let area = index == 0 ? wtoffline_map__capture0 : index == 1 ? wtoffline_map__capture1 : wtoffline_map__capture2
    if area.empty() || evt.areaId != get_area_id(area)
      continue
    var participants : array<EntityId>
    query() <| $ [es] (eid : EntityId; unit__missionName : string;
                        unit__ref : UnitRef; transform : float3x4; team : int)
      var footprint = transform[3]
      footprint.y = get_area_center_by_name(area).y
      if team == int(evt.army) && unit__ref.unit != null && unit__ref.unit.isAlive && is_in_mission_area(footprint, area)
        if wtoffline_player_actor(unit__missionName) || starts_with(unit__missionName, "ally") || starts_with(unit__missionName, "enemy")
          participants |> push(eid)
    for participant in participants
      createEntity("wtoffline_combat_record") <| $(init)
        init |> set("wtoffline_event__kind", "capture")
        init |> set("wtoffline_event__victim", participant)
        init |> set("wtoffline_event__offender", participant)
        init |> set("wtoffline_event__part", area)
        init |> set("wtoffline_event__participants", length(participants))

// Only a just-created generation named by the stock init event enters this
// state. Its HUD/AI spawn-ready acknowledgement is still pending.
def ground_spawn_recheck(unit : Unit const?; preferred : string; side : string;
    source : EntityId; var radius : float&; var position : float3&) : string
  if unit == null || !unit.isAlive || unit.isLoading || unit.isDelayed || !unit.isGroundModel
    return ""
  radius = ground_spawn_unit_radius(unit)
  let target = ground_spawn_choose(preferred,side,radius,source,unit.eid)
  if !target.empty()
    position = get_area_center_by_name(target)
  return target

[es(tag=server,no_order)]
def ground_spawn_finish_human_es(act : UpdateStageInfoAct; eid : EntityId; wtoffline_request__readyEid : EntityId;
    var wtoffline_request__target : das_string&; var wtoffline_request__pending : float&;
    var ground_spawn__holding : bool&; var ground_spawn__radius : float&; var ground_spawn__position : float3&;
    var ground_spawn__next : float&)
  if wtoffline_request__pending != -3.0 || act.curTime < ground_spawn__next
    return
  ground_spawn__next = act.curTime+0.25
  query(wtoffline_request__readyEid) <| $ [es] (unit__ref : UnitRef; unit__missionName : string)
    let unit = unit__ref.unit
    if unit == null || !unit.isAlive
      ground_spawn__holding = false
      wtoffline_request__pending = 0.0
      return
    let target = ground_spawn_recheck(unit,"{wtoffline_request__target}","ally",eid,ground_spawn__radius,ground_spawn__position)
    if target.empty()
      return
    wtoffline_request__target := target
    wtoffline_request__pending = -2.0
    wtoffline_place_replacement(unit__missionName,target)
    print("WTOFFLINE player native init placement target={target} pos={unit.pos}\n")

[es(tag=server,no_order)]
def ground_spawn_finish_legacy_bot_es(act : UpdateStageInfoAct; eid : EntityId; wtoffline_bot__readyEid : EntityId;
    wtoffline_bot__actor : string; var wtoffline_bot__target : das_string&; var wtoffline_bot__pending : float&;
    var ground_spawn__holding : bool&; var ground_spawn__radius : float&; var ground_spawn__position : float3&;
    var ground_spawn__next : float&)
  if wtoffline_bot__pending != -2000.0 || act.curTime < ground_spawn__next
    return
  ground_spawn__next = act.curTime+0.25
  query(wtoffline_bot__readyEid) <| $ [es] (unit__ref : UnitRef; unit__missionName : string)
    let unit = unit__ref.unit
    if unit == null || !unit.isAlive
      ground_spawn__holding = false
      wtoffline_bot__pending = 0.0
      return
    let side = starts_with(wtoffline_bot__actor,"ally_") ? "ally" : starts_with(wtoffline_bot__actor,"enemy_") ? "enemy" : ""
    let target = ground_spawn_recheck(unit,"{wtoffline_bot__target}",side,eid,ground_spawn__radius,ground_spawn__position)
    if target.empty()
      return
    wtoffline_bot__target := target
    wtoffline_bot__pending = -1.0
    wtoffline_place_replacement(unit__missionName,target)
    print("WTOFFLINE AI native init placement actor={unit__missionName} target={target} pos={unit.pos}\n")

// Ordinary Ground RB spawn requests
// Ground spawn clearance v1
