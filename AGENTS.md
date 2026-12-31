# Otto

A Factorio mod that drives cars and tanks to a place the player picks, or to the player.

The rules, Factorio notes and release steps shared by all mods are in `../AGENTS.md`. Read that file too.

## License

The MIT license doesn't cover the graphics (the thumbnail).

## Code

- `otto.lua`: starts and ends trips, and handles the keys and events.
- `map.lua`: what is on the ground, and where a vehicle fits.
- `planner.lua`: finds a route that the vehicle can drive.
- `smooth.lua`: makes the route straight and fast.
- `driver.lua`: drives the route, and brakes for whatever is in the way.
- `faster.lua`: on long trips, looks for a longer way that is faster, like a road.
- `closest.lua`: finds the best place to stop when the vehicle can't get to the player who called it.
- `record.lua`: remembers the last trip of each player, and saves it to a file for `/otto-export`.
- `show.lua`: draws the routes for players who turned that on.

A vehicle must never hit anything or anyone. When it isn't sure, it stops or refuses the trip.

## Testing

`bash tests/run.sh` tests the mod in the real game, without a window and without touching your own
saves, mods or settings. It takes less than a minute. Run it after every change to the code. Put
`SPACE_AGE=1` in front of the command to load Space Age too. If a run fails, it keeps its logs and says
where they are. `bash tests/runner.sh` checks that `run.sh` notices a failed run. It doesn't need the game.

`tests/otto-test` drives cars and tanks past walls, gates, belts, trains and people, and over real
ground with trees and water. It checks that nothing is damaged, and that a car drives straight and at
full speed on a road.
