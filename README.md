# Otto the Autopilot

A Factorio mod that lets your car or tank drive by itself. It drives to a place you pick, or comes to
you when you call it.

## How to use it

- **Call your vehicle** (Alt+V, or the button on the shortcut bar): the last car or tank you used
  drives to you. If you can't use that one, the nearest empty one comes, but never one that another
  player drove last. The button is lit while your vehicle looks for a way and drives. Press the key again
  to call it off.
- **Drive to this place** (Ctrl+Alt+right-click on the ground or on the map): the vehicle you are driving
  goes there. Press a driving key to take over at any time. If another player takes the wheel on the way,
  it is their trip from then on. They get the messages, and see the planned way if they turned that on.
- **Then drive to this place** (Shift+Ctrl+Alt+right-click): adds another place to the trip. The vehicle
  plans the way there while it drives, so most of the time it doesn't have to stop in between.

You can change the keys under Settings > Controls.

To see the way that your vehicles plan and drive, turn on "Show the planned way" under Settings > Mod
settings > Per player. Green is fast, red is slow and blue is reverse.

## How it drives

It is fast on straight roads and careful everywhere else:

- It looks for a way first. If there is none, it stays where it is and tells you why.
- It plans a long way in pieces, so it can start sooner and plan the rest while it drives. If it then
  finds no safe way to go on, it stops at a free place on the way and tells you.
- On long trips with roads around, it looks for the fastest way, not the shortest. It takes a longer way
  if that is clearly faster.
- If you call it and it can't get to you, it comes as close as it can. It takes a place that is a bit
  farther away if it gets there much sooner.
- If it can't get to one of the places you picked, it leaves that one out and goes on to the next.
- It keeps away from trees and walls where a slightly longer way is faster. In narrow places it has to slow
  down, and it takes a while to get fast again.
- It picks long straight lines and wide bends where it can. On straight lines it drives as fast as your
  vehicle and its fuel allow. It slows down in bends, in narrow places and near players.
- It stops for players, other vehicles, and things that are built in front of it. Then it waits or
  looks for another way.
- It opens your gates, and waits at rails until no train can reach the crossing in time.
- It doesn't go near enemy bases, but it doesn't look out for enemies that attack on the way.
- It doesn't drive through gaps that are only just wide enough, so it may refuse a way that you could
  drive yourself. This happens most in thick forests.
- It only stops where there is enough free space, so it can stop a few tiles away from you. It never
  parks on belts or rails.
- It can't start while it stands on a fast belt, because the belt moves it away from its route.
- It needs fuel, and it can only use land that you have already explored.

## If something goes wrong

Type `/otto-export` in the chat. This saves your last trip and the ground around it to a file in the
`script-output/otto` folder, next to your saves folder. Add that file when you report a problem. It also
works while the vehicle is still on its way. Do it soon after the trip, because the file shows the ground
as it is at that moment.

## Before you remove the mod

Wait until all trips have ended, and then save. If you remove the mod while a vehicle is on its way, that
vehicle keeps going without a driver. It stops when you add the mod again.

## Tests

`bash tests/run.sh` tests the mod in the real game, without a window and without touching your saves.

## License

Everything except the graphics is MIT, see `LICENSE`. The graphics are the thumbnail (`thumbnail.png` and
`thumbnail.webp`). The MIT license doesn't cover them, and I don't claim copyright on them.
