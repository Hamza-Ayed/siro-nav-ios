# Changelog

## 0.2.0 (2026-12-04)

- Routes come from Siro Maps only. 0.1 called the public OSRM demo server (router.project-osrm.org)
  for every route, without the customer's key; failures now raise `NavRouteError` with a stable
  `code` and an Arabic `message`.
- Maneuvers sit at the start of their `interval` on the route.
- Rerouting: leaving the route for 2 s fetches a new route from the driver's position and heading,
  through the stops not reached yet. Before, the deviation was reported and nothing fetched a route.
- `SiroNavController.navigate(from:to:waypoints:fare:)` fetches and starts in one call.
- `NavConfig.vehicle` (car, motorcycle, bicycle, walking) sets the routing profile and GPS distances
  (off-route 55 m for a car, was 30 m). Unknown iOS course/speed (-1) are derived from movement.
- Instruction timing ported from siro_nav for Flutter: advance, prepare and "now" stages by speed;
  close maneuvers chained into one sentence ("ثم ...").
- Voice: male and female packs (247 clips each), tunnels and bridges, roundabout exits, cameras with
  their limit, overspeed, rerouting and arrival. Several ids used before had no clip, and the
  resources were flattened (`.process`), which left room for one voice only; they are now copied.
- Cameras: announced once within 300 m; overspeed only when the limit is known.
- Steps carry `envNext`, `envVariant`, `lanes` and `laneHint` from the server.
- `SiroNavView` shows an arrow for every maneuver sign. The sample adds the API key to Siro tile
  requests (place layers need it) and redraws the route after a reroute.
- `swift test` runs on macOS (the sample target builds as a stub there). New tests parse and drive a
  real route, reroute through stops, and an opt-in live test runs with `SIRO_LIVE_KEY=... swift test`.
