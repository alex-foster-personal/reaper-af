# reaper-af

reaper-af is a macOS process monitor that groups every process under the app macOS holds responsible for it, and tells you who owns a PID or who is using a directory. It is for Mac users, especially those running many developer tools or coding agents, who need to see what is eating memory and stop the right thing.

Started Tue 22 Sep 2026 as a private tool. This public copy was cleaned up and published, with a fresh history, on Wed 23 Dec 2026.

![The reaper-af window, drawn with made-up processes: groups by owner, one group opened, how each owner is known, the guesses filter, a search for node, and the Chrome tab](docs/demo.gif)

It has three parts:

- A command line sampler (`sampler/responsible.py`), which needs no build step.
- A Mac app with a window (a **Responsible** tab and a **Chrome** tab) and a menu bar item.
- `bin/reaper-af-who`, a short command for scripts and coding agents.

## Requirements

- macOS 14 or later.
- Xcode Command Line Tools (`xcode-select --install`), with Swift 5.9 or later to build the app. They also provide `/usr/bin/python3`, which the sampler runs under.
- Google Chrome, only for the Chrome tab.

There are no third-party packages.

## Install

```
git clone https://github.com/alex-foster-personal/reaper-af.git
cd reaper-af
./build.sh
open build/reaper-af.app
```

`build.sh` writes `build/reaper-af.app` and signs it ad hoc. It installs nothing. To keep the app, drag it to `/Applications` yourself.

Optional, to run `reaper-af-who` from anywhere, link it into `~/.local/bin` and make sure that folder is on your `PATH` (the link points back into the clone, so keep the clone):

```
mkdir -p ~/.local/bin
ln -s "$PWD/bin/reaper-af-who" ~/.local/bin/reaper-af-who
```

## Use

### Without building

```
/usr/bin/python3 sampler/responsible.py                 # table of groups
/usr/bin/python3 sampler/responsible.py sample          # everything, as JSON
/usr/bin/python3 sampler/responsible.py kill 4321:1700000000
/usr/bin/python3 sampler/responsible.py bench           # compare memory readings with top
```

### Who owns a PID, or who is using a directory

```
bin/reaper-af-who 4321 4322
bin/reaper-af-who --path ~/projects/example
```

`reaper-af-who PID` prints the group, how it was decided, the responsible process, the parent chain, and the Claude Code or Codex session if there is one. It exits 0 if every PID is running and 3 if any is not.

`reaper-af-who --path` lists your processes that have their working directory, binary or an open file inside the directory:

| exit | status | meaning |
|--:|:--|:--|
| 0 | idle | none of your processes was found using it |
| 1 | busy | at least one is using it |
| 3 | UNKNOWN | a process could not be read, so treat it as busy |
| 2 | | bad arguments, or not a directory |

Read the limits under Known gaps before you delete anything on the strength of an `idle`.

### The app

The **Responsible** tab shows group, then process, with memory, share of RAM, compressed memory, CPU, disk rates, threads, ports, age, user and "How we know". It refreshes every 5 seconds while the tab is open. Right-click a row to quit (SIGTERM) or force kill (SIGKILL) a process or a whole group; both ask for confirmation.

The **Chrome** tab reads Chrome's own Task Manager, ranks tasks by memory, and can press its **End task** button. The tab stays in the tab strip and reloads when clicked. This is a kill, not a discard: unsaved page state is lost. Chrome's Browser and GPU processes are refused.

The menu bar item shows the process count, a zombie count (`3z`), and a load multiple when load passes 4 per core. It refreshes once a minute. Closing the window leaves it running; quit from its menu.

### The same actions from a shell

```
APP=build/reaper-af.app/Contents/MacOS/reaper-af
$APP --responsible                      # table (--json for the raw sample)
$APP --responsible-kill 4321:1700000000 # add --force for SIGKILL
$APP --chrome
$APP --chrome-kill 4321                 # no confirmation prompt
$APP --help
```

A kill takes `PID:START`, where `START` is the process start time from `sample`. If any argument is not in that form, nothing is signalled. If the PID now belongs to a process with a different start time, it is refused.

### Naming your own processes

Set `REAPER_AF_OWNER` in the environment of anything you launch and reaper-af can file it under that name:

```
REAPER_AF_OWNER=example-worker ./run-worker.sh
```

macOS's answer comes first, so a process that belongs to a real app stays grouped under that app.

### Permissions

The Chrome tab needs Accessibility (System Settings > Privacy & Security > Accessibility); the tab has a button for it. Nothing else asks for a permission. When you run `--chrome` from a terminal, macOS may attribute the request to the terminal instead of the app. Because the build is signed ad hoc, you may need to grant it again after rebuilding.

## How it works

For each process the sampler asks macOS for its responsible PID (`responsibility_get_pid_responsible_for_pid`). Unlike the parent PID, this does not change when a parent exits.

- If the responsible process is a real app that is not a terminal, that app is the group.
- If it is a terminal or a script, the sampler walks up the parents looking for an owner: `REAPER_AF_OWNER`, a launchd label, a Claude Code or Codex session, or a known agent binary. Failing that it uses the working directory (the `PWD` the process was given).
- A process that is its own responsible process goes by its `.app`, then the markers above, then what launched it. Failing those, system binaries and other users' processes go under `macOS (system)`, and the rest go by their terminal or working directory. Whatever is left is `UNATTRIBUTED` and counted.

"How we know" says which of these was used. Entries marked weak, or based on a working directory, are guesses, and the "Unattributed and weak only" filter lists them.

Memory is `phys_footprint` from `libproc`, which includes compressed and swapped pages. Other users' processes cannot be read that way, so their figures come from `ps` and `top`. A value that cannot be read shows as `--`, not 0.

Process figures in the app come from the sampler's JSON; the menu bar's load and memory lines are read directly from macOS. reaper-af makes no network requests and writes no files of its own. It reads command lines and a few environment variables of your own processes to work out owners; full command lines, inline code (`sh -c`, `node -e`) and environments are not included in the output, though names, session ids, `REAPER_AF_OWNER` values and working directories taken from them are.

## Test

```
/usr/bin/python3 -m unittest discover -s tests -v
./build.sh && build/reaper-af.app/Contents/MacOS/reaper-af --selftest
```

The Python tests run against your live process table and can take a minute on a busy machine. One test sends a real SIGTERM to a child it started, and is skipped unless you set `REAPER_AF_LIVE_KILL=1`. Neither command opens a window or touches Chrome.

`$APP --render-preview DIR` draws the real window with made-up processes to PNG files, without putting it on screen. The picture at the top is made from them.

## Uninstall

Quit reaper-af from the menu bar, then delete the app and the clone. If you made the link, `rm ~/.local/bin/reaper-af-who`. If you granted Accessibility, remove the entry in System Settings. macOS may keep window settings, which `defaults delete io.github.alex-foster-personal.reaper-af` removes.

## Known gaps

- Built and tested on macOS 27 on Apple silicon with Swift 6.4. The stated minimums (macOS 14, Swift 5.9) and Intel Macs have not been tried.
- It shows what is running now. It keeps no history and does not detect leaks.
- `who --path` looks only at your own processes, not root's or other users'. It does not see memory-mapped files. `idle` is a snapshot, not a lock.
- Other users' processes have no disk rate and cannot be killed from here.
- Killing a group signals every process listed in it. Only PID 1, the sampler and its parent, and `launchd`, `kernel_task`, `WindowServer` and `loginwindow` are refused.
- Start times are compared to the second.
- The responsibility call is not a documented Apple API and could change in any macOS release.
- Session names depend on environment variables that Claude Code and Codex set, which they could rename.
- The Chrome tab depends on Chrome's English menu and button names ("Window", "Task Manager", "End task") and on its column order. It works with `com.google.Chrome` only. Reading Chrome and ending a task have no automated test; only the parsing and refusal rules do.
- The "may hold unsaved work" mark is a guess from the tab title.
- The window and menu bar item have no automated UI tests.
- `bench` can report differences from `top`, because the two readings are taken at different moments and do not always agree.
- There is no signed or notarised download. Build it from source.

## Licence

Apache-2.0. See [LICENSE](LICENSE). Copyright 2026 Alex Foster.
