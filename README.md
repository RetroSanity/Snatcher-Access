# Snatcher Access

A screen reader mod for **Snatcher** (USA, Sega CD), played in the [BizHawk](https://github.com/TASEmulators/BizHawk) emulator. It reads the game aloud so blind players can play it from start to finish.

This repository contains only the mod. It does not include BizHawk, the Sega CD BIOS, or the game. You need your own copies of all three.

## Download

Get the latest zip from the [Releases page](../../releases/latest).

## What you need

1. BizHawk for Windows, a recent version that can open CHD files (made with BizHawk 2.11).
2. The USA Sega CD BIOS, set up in BizHawk (Config menu, Firmwares).
3. Your own Snatcher (USA) Sega CD disc image, as a .chd file or a .cue file with its .bin files.

## Installing

1. Unzip the release anywhere, for example inside your BizHawk folder. Keep `snatcher-access.lua`, `prism.dll` and the `sounds` folder together.
2. Open BizHawk and load your Snatcher (USA) disc image.
3. Open the Tools menu, then Lua Console.
4. In the Lua Console, open the Script menu, choose Open Script, and pick `snatcher-access.lua`.
5. You hear Snatcher Access say that it is ready, with its version number. Go back to the game window.

## Speech

The mod speaks through [Prism](https://github.com/ethindp/prism) (`prism.dll`, included), which works with NVDA, JAWS, Narrator and other screen readers, or a Windows voice if no screen reader is running. If Prism cannot start, the mod uses BizHawk's own speech if your BizHawk has it (`speech.say`), and otherwise the Windows voice. Everything said is also written to `snatcher-speech.log` next to the script.

### "Return to control screen, initialize at option screen"

The game shows this when the backup memory BizHawk keeps for Snatcher is empty and not set up, so it cannot save (any saves in it are already gone). Choose **File > Close ROM** in BizHawk, delete `Snatcher (USA).SaveRAM` from BizHawk's `Genesis\SaveRAM` folder, and open the game again. BizHawk creates new backup memory that is already set up.

### No speech?

Every time the script starts, it writes `snatcher-debug.log` next to `snatcher-access.lua`. It records which voice the mod found (Prism, BizHawk speech or the Windows voice) and why any of them failed. Please attach `snatcher-debug.log` and `snatcher-speech.log` when you report a problem.

## Starting the game

At the backup memory question, choose Internal backup RAM (Up and Down, then Start). At the title screen choose New game or Continue with Up and Down, then press Start.

- **New game** opens Options. Move down to Quit and press C to begin.
- **Continue** lists your investigation files with play time and number of saves. Choose one and press Start, then go to Quit in Options and press C.

## Game controls

Snatcher uses three buttons. By default:

- **C**: select a command, advance text, and shoot.
- **B**: cancel, go back out of a menu.
- **A**: draw or put away your blaster in shooting scenes.
- **Start**: start, and skip some cut scenes.

The layout can be changed in Options, Controls. The mod follows it, including when the game names a button.

These are Genesis buttons. With BizHawk's standard controller setup an Xbox controller has them on different letters: **Y** is Genesis C (select and shoot), **A** is Genesis B (cancel), and **X** is Genesis A (draw the blaster). When aim assist is off, the mod tells you at the start of each shooting scene which keys and buttons draw your blaster.

## What is read

- Every line of text, with the speaker's name.
- Every command menu and list, with the position, like "Look, 2 of 5".
- The backup memory question, the title choice, the investigation files, and every Options setting.
- Save slots, the computer Jordan, and the game over menu.
- Picture words in the opening: the dedication, place and date captions, the cast and staff credits, and the Junker Headquarters caption.
- In the hospital morgue, the faces that Metal Gear rebuilds from the skulls are named one by one, because they are only shown as pictures.
- The end of an act, which is only drawn on screen, is said before the save question, for example "Act 2 end".

Voiced scenes have no text in this version of the game, so the mod stays quiet while the actors speak.

## Shooting scenes

Enemies appear in one of nine spots: up left, up, up right, left, center, right, down left, down, down right. Each one is spoken ("Enemy up left", "Civilian right, don't shoot") and plays a sound. Left and right in your headphones match the screen. A high pitch is the top row and a low pitch is the bottom.

Enemies beep from where they are, over and over: slowly at first, then faster the longer the enemy stays, because enemies attack if left too long. Only one enemy beeps at a time, the one that has been there longest (where aim assist points); a newer enemy gives a single beep from its spot. Civilians make one soft falling tone.

**Aim assist** is on by default (G turns it off and on). At the start of each shooting scene it draws your blaster for you ("Blaster ready"), and it points your aim at the oldest enemy on screen, so you only need to press C when you hear "Enemy". Holding the D pad yourself always overrides it, and it never aims at civilians.

Without aim assist: press A to draw your blaster, hold the D pad toward the target (both directions for corners, nothing for the center) and press C to shoot.

A short chime means you destroyed an enemy. Shooting a civilian says "You shot a civilian!". Getting hit plays a buzz and says your life, like "Hit! Life 4". The start of each scene says which button fires, and "Shooting over" tells you when it ends, because some scenes go straight on into speech with no text.

Bosses, like the snatcher at Freddy's apartment, attack from more than one spot (her head is "up", her body "center"). Every attack is spoken and aimed at like an enemy, and each one you leave hurts you, so keep firing.

The Junker HQ shooting range uses the same nine spots, so practise there.

At the end of Act 2 the Chief holds Mika hostage, chained in the middle with her arms out. Shoot only where you hear "Enemy". "Civilian" is Mika, and "Chief behind Mika, left" (or right) means he is leaning out behind her arm: a shot there hits her and costs you two lives. While your blaster points at her he shoots you, so with aim assist on, aim rests in a corner when nothing is showing. Without aim assist, hold a corner direction between shots.

## Videophone

Choose Use Metal Gear, Videophone, Call. The arrows move between keys and each key is spoken. C types a key and reads back the number so far. B deletes a digit. A number the game knows dials as soon as you type its 6th digit. If 6 digits do nothing, the mod tells you the number is not listed: press B to fix it, or type 4 more keys to dial it anyway. A number that is not in service only shows a picture, so the mod says "Not in service".

The pad has no hang-up key: once it is open, the only way to close it is to dial. To give up on a call, type any 10 keys; that number is not in service and you are taken back to where you were. The pad starts on 0 each time. Its layout is 1 2 3, 4 5 6, 7 8 9, then star, 0, hash.

When a question needs a number typed (Katrina asks her father's age), the same number pad is used and read the same way: type the digits, then press Start to answer.

## Jordan's name keyboard

When Jordan's ID file asks for a name, each key is spoken as you move: A to M on the top row, N to Z on the second, and dash, full stop, apostrophe, delete, space and OK on the bottom row. The select button (C with the standard controls) types the key and reads back the name so far. Choose OK to search. Keys are spoken as soon as the cursor moves.

The same keyboard is read when a question needs a word typed (at Gibson's house, the hospital list at Gillian's apartment, Napoleon's password on the videophone, or naming the patient at Outer Heaven); there, press Start when the answer is complete.

## Dark rooms

In a dark room Metal Gear turns on a light (Use Metal Gear, Turn On Light). Look and Investigate then act on whatever is in the middle of the beam. Hold B and use the direction pad to move the beam; without B the pad moves through the commands as usual. As the beam moves the mod names what it is on, for example "The vase", "Edge of the drawer, not in the middle of the beam", "Between two things" or "Nothing". Press L, or the right bumper, to hear what the beam is on and the direction of everything else in the room, nearest first, such as "The drawer: a little down and right". The beam is quick, so tap the direction while holding B to make small moves.

## Montage

When you build a montage on Jordan, each face shape, eyes, nose, mouth and hair style is only a picture, so the mod describes it after its name, for example "Nose 1, small, sharply pointed nose, 1 of 6".

## Pictures with information

A few things the game only shows as pictures are added to what Metal Gear says. Looking at Alton Plaza's advertising display tells you the videophone numbers on its adverts (Plato's Cavern is 69-1170). Gibson's floppy disk is read out in full.

## Long menus

Menus with more choices than fit on screen, like Jordan's fact file, turn pages as you scroll. Each choice is still read with its place in the whole list, for example "Politics, 7 of 8".

## Long entries

Jordan's fact file entries and other long texts on Jordan's screen fill several pages, and the game waits for you on each one. The mod reads one page at a time and ends it with its page number, for example "Page 1 of 4. Press C for the next page." Press the select button (C with the standard controls) to go on. The reread key reads the page on screen again.

## Automatic updates

Each time the script starts, it checks this repository for a newer published release. If there is one, it says "Downloading Snatcher Access" and the version, downloads the new files listed in that release's `manifest.txt`, checks their sizes, replaces the old files and restarts itself. Only published releases are installed. If you are offline or anything goes wrong, nothing is changed. To turn updates off, put an empty file called `no-update.txt` next to `snatcher-access.lua`.

## Mod settings

**Mod settings** is an extra choice at the end of the Metal Gear menu (Use Metal Gear) and of the title screen menu: press Down on the last choice to reach it, then C, A or Start to open it (B backs out). **O** on the keyboard, or **Back** on an Xbox controller, opens it anywhere except during a shooting scene. Up and down move, left and right change a setting, the select button chooses, and the cancel button (B) or Escape goes back. While it is open the game ignores your buttons.

- **Audio settings**: the volume of the enemy beeps, the civilian warning sound, and the hit and kill sounds, in steps of 10 percent. Each change plays the sound.
- **Controls**: change the keyboard key or controller button for each mod action. Choose an action and press the new key or button; Left clears it. Keys and buttons the game uses are refused. **Reset all controls** puts the defaults back.
- **Aim assist**, **target speech** and **target sounds** on or off.

Settings are saved in `snatcher-settings.txt` next to the script.

## Mod keys and buttons

These are the defaults; change them in Mod settings, Controls.

| Key | Xbox controller | What it does |
| --- | --- | --- |
| R | Left bumper | Repeat the last thing said |
| T | B button | Read the current message again |
| M | | Read the whole menu, or the current choice on special screens |
| L | Right bumper | Life and targets in a shooting scene, or where things are in a dark room |
| V | | Spoken target positions on or off |
| B | | Target sounds on or off |
| G | | Aim assist on or off |
| Control | | Stop speech |
| K | | Help, which lists your current keys |
| O | Back | Open Mod settings |

The Xbox buttons listed are ones BizHawk gives to Genesis buttons that Snatcher does not use (Y, Z, X and Mode), so they do not affect the game.

## Known limits

- Picture captions later in the game, after the opening, are not read yet.
- The act number on the investigation files is not read.

If a screen is silent, please open an issue saying what it was and what you did to get there.

## Credits

Speech uses [Prism](https://github.com/ethindp/prism), licensed under the Mozilla Public License 2.0. Its licence and the licences of the parts it uses are in the `prism-licences` folder.
