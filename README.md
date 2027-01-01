# Otto the Autopilot

Pick a spot on the ground or the map and Otto will drive you there. Left your car or tank somewhere? Call it to you.

## Controls

| Action | Default shortcut | What happens |
| --- | --- | --- |
| Call your vehicle | Alt+V or the shortcut bar button | Otto brings your car or tank to the spot where you called it. Press again to cancel. |
| Drive here | Ctrl+Alt+right-click | From the driver's seat, pick a destination on the ground or the map. This replaces your current trip. If Otto is already driving, it keeps going while it plans the new route. It stops if that takes longer. |
| Add a stop | Shift+Ctrl+Alt+right-click | Add a destination at the end of the trip. If you haven't started a trip yet, this starts one. |

Change the shortcuts under **Settings → Controls**.

**Taking over.** Press a driving key to take the wheel. If the map is open, close it first. If another player takes the driver's seat during a trip, Otto sends them the updates and uses their route display setting.

**Calling a vehicle.** Otto tries the last car or tank you drove, even if it's far away. If it's gone, occupied or on another surface, Otto looks within 500 tiles for the nearest empty, fueled vehicle on your team. It skips vehicles already on a trip and each other player's last vehicle. If your last vehicle is out of fuel, Otto tells you and doesn't send another one. The shortcut stays lit while Otto plans the route and drives to you.

**Seeing the route.** Turn on **Show planned routes** under **Settings → Mod settings → Per player**. Green means fast, red means slow and blue means reverse. The thin white line shows the part Otto is still planning.

## How Otto chooses a route

- On long trips, Otto plans the first stretch and starts driving while it works out the rest. If it can't find a safe way forward, it stops and tells you.
- A longer route can be quicker. Otto may take a road or go around a patch of trees to avoid slowing down and having to speed up again.
- Otto slows down for bends, tight gaps and nearby players. It may avoid a gap you could drive through yourself, especially in a dense forest.
- Otto usually plans the next stop before you reach the current one. If it can't reach a stop, it may skip it and continue with the others.
- Belts don't push your vehicle during a trip. They do again when the trip ends.
- Otto looks for parking spots away from belts and rails. If Otto can't reach you, it gets as close as it can. It may stop a little farther from you if that saves a lot of driving time.

## What to watch for

- Check the fuel before you leave.
- Otto can only plan through terrain the game has generated.
- Otto opens your team's gates and checks crossings for trains. It tries to avoid enemy bases, but it won't dodge enemies that attack along the way.
- Otto brakes for players, other vehicles and obstacles in its path. It waits for the way to clear or looks for another route.
- Give Otto room to brake. A fast car can hit a wall built too close in front of it.

## Reporting a problem

Type `/otto-export` in chat and attach the file to your report. You'll find it in `script-output/otto` in your Factorio user data folder. You can do this during a trip or after it ends. Export soon after the problem happens. Otto reads the surrounding terrain while it saves the file, so later changes may show up in the report.

## Before removing Otto

Wait for every trip to end, then save the game. If you remove Otto during a trip, an empty vehicle can keep driving on its own. When you add Otto back, it applies the brakes to empty cars and tanks.

## Tests

Run `bash tests/run.sh` to test Otto in Factorio without opening a window or touching your saves.

## License

Everything except the graphics is covered by the MIT License. See `LICENSE`. The license doesn't cover the thumbnail files (`thumbnail.png` and `thumbnail.webp`). I don't claim copyright on those images.
