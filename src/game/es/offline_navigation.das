module offline_navigation shared

require DagorMath
require math
require math.base
require ecs
require Dacoll

let OFFLINE_NAV_GRID_WIDTH = 25
let OFFLINE_NAV_GRID_HALF = 12
let OFFLINE_NAV_GRID_SPACING = 8.0
let OFFLINE_NAV_LOCAL_HORIZON = 72.0
let OFFLINE_NAV_MAX_EXPANSIONS = 400

// maxSlope is an absolute rise/run limit: 0.5 is approximately 26.6 degrees.
// These functions only inspect the real world and return destinations. The
// caller keeps ownership of native vehicle movement, physics and dynamic units.
def offline_navigation_project(point : float3; var ground : float3&) : bool
  let origin = point + float3(0.0, 128.0, 0.0)
  var distance = 512.0
  if !tracedown_normalized(origin, distance, ETF_LMESH | ETF_HEIGHTMAP)
    return false
  ground = float3(point.x, origin.y - distance, point.z)
  return true

// Check the whole connection in pieces, following the actual ground height.
// The sphere represents body clearance above the ground, not a thin centre ray.
def offline_navigation_segment(fromPos, toPos : float3;
                                clearanceRadius, maxSlope : float) : bool
  if clearanceRadius <= 0.0 || maxSlope <= 0.0
    return false
  var horizontal = toPos - fromPos
  horizontal.y = 0.0
  let horizontalDistance = length(horizontal)
  if horizontalDistance < 0.01
    return abs(toPos.y - fromPos.y) < 0.1
  let samples = max(1, int(ceil(horizontalDistance / OFFLINE_NAV_GRID_SPACING)))
  let horizontalStep = horizontalDistance / float(samples)
  let lift = float3(0.0, clearanceRadius + 0.3, 0.0)
  var previous = fromPos
  for sample in range(1, samples + 1)
    let fraction = float(sample) / float(samples)
    let candidate = fromPos + (toPos - fromPos) * fraction
    var projected : float3
    if !offline_navigation_project(candidate, projected)
      return false
    if abs(projected.y - previous.y) > horizontalStep * maxSlope
      return false
    var hit = ShapeQueryOutput()
    if sphere_cast(previous + lift, projected + lift, clearanceRadius, hit)
      return false
    previous = projected
  return true

// Bounded local A*. A distant goal is reduced to a 72 m planning horizon;
// reaching that waypoint requires the caller to request the next local route.
// On success, result contains checked waypoints in travel order, excluding the
// current position. An already-reached goal succeeds with an empty result.
// Failure always leaves result empty; there is no unchecked direct fallback.
def offline_navigation_plan(start, goal : float3;
                             clearanceRadius, maxSlope : float;
                             var result : array<float3>&) : bool
  clear(result)
  if clearanceRadius <= 0.0 || maxSlope <= 0.0
    return false
  var startGround : float3
  if !offline_navigation_project(start, startGround)
    return false
  // Do not plan a ground route for a vehicle far above or below that surface.
  if abs(startGround.y - start.y) > clearanceRadius + 2.0
    return false
  var direction = goal - startGround
  direction.y = 0.0
  let goalDistance = length(direction)
  var localGoal = goal
  if goalDistance > OFFLINE_NAV_LOCAL_HORIZON
    localGoal = startGround + direction * (OFFLINE_NAV_LOCAL_HORIZON / goalDistance)
  // Capture-volume centres can have a different height from the ground.
  localGoal.y = startGround.y
  var goalGround : float3
  if !offline_navigation_project(localGoal, goalGround)
    return false
  // Most open-ground requests need one checked leg rather than a grid search.
  if offline_navigation_segment(startGround, goalGround, clearanceRadius, maxSlope)
    if goalDistance > 0.25
      push(result, goalGround)
    return true

  let goalX = int(floor((goalGround.x - startGround.x) / OFFLINE_NAV_GRID_SPACING + 0.5)) + OFFLINE_NAV_GRID_HALF
  let goalZ = int(floor((goalGround.z - startGround.z) / OFFLINE_NAV_GRID_SPACING + 0.5)) + OFFLINE_NAV_GRID_HALF
  if goalX < 0 || goalX >= OFFLINE_NAV_GRID_WIDTH || goalZ < 0 || goalZ >= OFFLINE_NAV_GRID_WIDTH
    return false
  let startIndex = OFFLINE_NAV_GRID_HALF * OFFLINE_NAV_GRID_WIDTH + OFFLINE_NAV_GRID_HALF
  let goalIndex = goalZ * OFFLINE_NAV_GRID_WIDTH + goalX
  if startIndex == goalIndex
    if !offline_navigation_segment(startGround, goalGround, clearanceRadius, maxSlope)
      return false
    if goalDistance > 0.25
      push(result, goalGround)
    return true

  // Ground state: 0 unknown, 1 projected, -1 no ground. Search state:
  // 0 unseen, 1 open, 2 closed. All storage has a fixed 625-node upper bound.
  let nodeCount = OFFLINE_NAV_GRID_WIDTH * OFFLINE_NAV_GRID_WIDTH
  var positions : array<float3>
  var groundState : array<int>
  var searchState : array<int>
  var cost : array<float>
  var parent : array<int>
  for _index in range(nodeCount)
    push(positions, float3())
    push(groundState, 0)
    push(searchState, 0)
    push(cost, FLT_MAX)
    push(parent, -1)
  positions[startIndex] = startGround
  groundState[startIndex] = 1
  searchState[startIndex] = 1
  cost[startIndex] = 0.0
  var reached = false
  for _expansion in range(OFFLINE_NAV_MAX_EXPANSIONS)
    var current = -1
    var bestScore = FLT_MAX
    // A strict comparison gives stable, lowest-index tie breaking.
    for index in range(nodeCount)
      if searchState[index] != 1
        continue
      let x = index % OFFLINE_NAV_GRID_WIDTH
      let z = index / OFFLINE_NAV_GRID_WIDTH
      let dx = float(x - goalX) * OFFLINE_NAV_GRID_SPACING
      let dz = float(z - goalZ) * OFFLINE_NAV_GRID_SPACING
      let score = cost[index] + sqrt(dx * dx + dz * dz)
      if score < bestScore
        bestScore = score
        current = index
    if current < 0
      return false
    searchState[current] = 2
    if current == goalIndex
      // The grid centre and the requested local endpoint are distinct.
      if !offline_navigation_segment(positions[current], goalGround, clearanceRadius, maxSlope)
        return false
      reached = true
      break
    let currentX = current % OFFLINE_NAV_GRID_WIDTH
    let currentZ = current / OFFLINE_NAV_GRID_WIDTH
    // Fixed neighbour order, with every diagonal checked as a real corridor.
    for offsetZ in range(-1, 2)
      for offsetX in range(-1, 2)
        if offsetX == 0 && offsetZ == 0
          continue
        let nextX = currentX + offsetX
        let nextZ = currentZ + offsetZ
        if nextX < 0 || nextX >= OFFLINE_NAV_GRID_WIDTH || nextZ < 0 || nextZ >= OFFLINE_NAV_GRID_WIDTH
          continue
        let next = nextZ * OFFLINE_NAV_GRID_WIDTH + nextX
        if searchState[next] == 2 || groundState[next] < 0
          continue
        if groundState[next] == 0
          let point = startGround + float3(float(nextX - OFFLINE_NAV_GRID_HALF) * OFFLINE_NAV_GRID_SPACING,
                                           0.0, float(nextZ - OFFLINE_NAV_GRID_HALF) * OFFLINE_NAV_GRID_SPACING)
          var ground : float3
          if !offline_navigation_project(point, ground)
            groundState[next] = -1
            continue
          positions[next] = ground
          groundState[next] = 1
        let candidateCost = cost[current] + length(positions[next] - positions[current])
        if candidateCost >= cost[next]
          continue
        if !offline_navigation_segment(positions[current], positions[next], clearanceRadius, maxSlope)
          continue
        cost[next] = candidateCost
        parent[next] = current
        searchState[next] = 1
  if !reached
    return false

  var reversePath : array<float3>
  var cursor = goalIndex
  for _step in range(OFFLINE_NAV_MAX_EXPANSIONS)
    if cursor == startIndex
      break
    if cursor < 0 || cursor >= nodeCount
      return false
    push(reversePath, positions[cursor])
    cursor = parent[cursor]
  if cursor != startIndex
    return false
  var forwardPath : array<float3>
  for index in range(length(reversePath))
    push(forwardPath, reversePath[length(reversePath) - index - 1])
  if length_sq(positions[goalIndex] - goalGround) > 0.0625
    push(forwardPath, goalGround)
  // Greedy smoothing has an eight-node lookahead. Every shortcut receives the
  // same sphere/terrain checks; a failed shortcut never replaces a checked edge.
  var smoothPath : array<float3>
  var anchor = startGround
  var nextIndex = 0
  while nextIndex < length(forwardPath)
    let lastCandidate = min(nextIndex + 7, length(forwardPath) - 1)
    var chosen = -1
    for offset in range(lastCandidate - nextIndex + 1)
      let candidate = lastCandidate - offset
      if offline_navigation_segment(anchor, forwardPath[candidate], clearanceRadius, maxSlope)
        chosen = candidate
        break
    if chosen < 0
      return false
    push(smoothPath, forwardPath[chosen])
    anchor = forwardPath[chosen]
    nextIndex = chosen + 1
  for point in smoothPath
    push(result, point)
  return true
