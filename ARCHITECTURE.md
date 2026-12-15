# Architecture

How resonance.nvim is put together. The hard rules for editing it are in
`AGENTS.md`. This file explains the shape those rules protect. The source
is the final authority.

## Layers

```text
init.lua (public API)
   │ setup() / load() / import()            open_ui()
   ▼                                           ▼
loader/  ── control plane ──┐            ui/  ── read-only panel
  init     load, load_now,  │              init    window, keymaps
           deps, lifecycle  │              state   singleton st.state
  pack     vim.pack,:packadd│ (lazy)       render  full rebuild + spinner line
           dir cache        │              actions fetch, update, checkout, uninstall
  setup    build-wait,      │ (lazy)          │
           setup() order    │                 │
  spec     normalize a spec │                 │
  triggers event/cmd/keys/ft│                 ▼
  replay   event tracker,   │            scanner.lua ── read-only discovery
           replay           │                 │
  build    markers, run cmds│                 │
  dag      panel's DAG data │ (lazy)          │
   │                        │                 │
   ▼                        ▼                 ▼
builds.lua (build state)   registry.lua (pure shared data)  ◄── both sides
                           specs, triggers, disabled, load times, plugin dirs
utils.lua: get_pack(), notify(), event normalization, git-file hash
```

- The registry depends on nothing. The loader and the scanner both depend on
  it, and the scanner never requires the loader. Opening the panel must not
  install the loader's autocmds.
- `builds.lua` only holds state: it runs no processes and requires nothing
  from the loader. `loader/build.lua` runs the commands and reports into it.
- `scandir.lua` backs the opt-in `import()`. It is required only when the
  user calls it, and it registers specs through the public `load()`, so it
  adds nothing to the loader or to startup for configs that list specs by
  hand. Not to be confused with `scanner.lua`, which lists *installed*
  plugins for the panel.
- The loader installs its autocmds the first time it is used (`setup()` or
  `load()`), never at require time. `loader/pack.lua`, `loader/setup.lua`,
  and `loader/dag.lua` are loaded lazily on first use (never during
  `setup()` or plain `load()` without builds).

## Flow 0: startup and `VeryLazy`

- `setup()` and `load()` arm `User VeryLazy` (guarded, so only once). It
  fires at `UIEnter`, or at `VimEnter` when there is no UI, from autocmds in
  the `ResonanceVeryLazy` augroup. If startup is already over when
  Resonance is loaded, it fires on the next tick.
- `fire_verylazy()` runs the VeryLazy handlers synchronously, then calls
  `replay_for_buffer()` for every loaded buffer with a name (unless
  `setup({ replay = false })`). Synchronous on purpose: by then every
  handler has registered its triggers, and a scheduled replay would run
  after the `once` triggers were consumed.
- It waits for running installs: if `loader.installing()`, it queues
  itself with `loader.after_installs()`. `pack_install` in
  `loader/pack.lua` counts the installs and schedules the queue when the
  count drops to zero (`installing()`/`after_installs()` guard on
  `package.loaded` so they never force-load `pack.lua`).
- A `fired` flag keeps it to one fire even if both paths reach it. A
  generation counter, bumped by `_reset()`, makes callbacks armed by an
  older module instance do nothing (the test runner builds one per test).

## Flow 1: `load(spec)`

1. `spec.parse_config` works on a copy of the spec. It normalizes
   `plugin`, `setup`/`config` and `lazy`. `lazy = false` means `VimEnter`;
   `lazy = true` adds `User VeryLazy`. A spec with no trigger and no `lazy`
   field also loads on `VimEnter`. When that startup event is already over
   (`v:vim_did_enter`, `registry.verylazy_fired`), `load()` schedules
   `load_now` itself after registering the triggers.
2. The names, triggers and a retained copy of the spec are recorded in the
   registry. Build hooks go into `build_hooks`, and `check_and_build` runs
   for each one.
3. A single `load_now` closure is created for the whole spec and stored in
   `force_load_fns` under every member name, so dependency resolution works
   for any of them.
4. `triggers.register_all` registers the stubs in the augroup
   `Resonance_<first name>`. It returns two teardown lists: the command
   stubs, which are removed before `:packadd`, and everything else, which is
   removed after the load.
   - Events go through `utils.normalize_events`: `'VeryLazy'` and
     `'User Foo'` become User descriptors, and nested tables are normalized
     recursively. A list's own `pattern` applies to its native events only.
   - Native events are grouped by pattern, one autocmd per pattern. An
     unknown event name is reported with `utils.notify` and skipped; when
     Neovim rejects a list, the events are retried one by one so the valid
     ones still register.

## Flow 2: `load_now(ev)` (a trigger fires)

1. Mark this group as having fired for `ev.buf`. Run the cycle check,
   tracked with an ordered `visiting_path`.
2. Load the dependencies. A dependency that has its own spec goes through
   its own `load_now`. Any other dependency is installed with
   `pack.add(..., { load = noop_load })` and then `:packadd`ed. If a dependency
   fails, the parent is aborted.
3. Install the members with `pack.add` inside `pcall` (`loader/pack.lua`).
   Then confirm on disk that each directory exists, because `:packadd`
   reports success for a plugin that is not installed.
4. Remove the command stubs, then `:packadd` each member
   (`loader/pack.lua`).
5. Builds and setups (`loader/setup.lua`, loaded on first `load_now()`).
   Each member's `setup` runs exactly once:
   - Members listed before the first one with a running build are set up
     immediately.
   - The members from that one onward wait:
     - A load started by a command or a keymap waits up to 30 s
       (`builds.wait`). The stubs pass `triggers.USER_ACTION` to
       `load_now`, and the `visiting_path` carries it to the dependencies.
       The trigger that fired decides, not the triggers the spec has.
     - Any other load sets them up in `builds.on_complete` once every build
       has settled.
   - A failed build still gets its plugin set up.
6. Remove the remaining triggers and record the load time in
   `registry.load_times`.
7. Replay, once per spec, and only when an event loaded it (a `cmd` or
   `keys` load has no event to replay). It lives in `loader/replay.lua`:
   - Before anything loads, `replay.snapshot(ev.event)` records the
     augroups that exist on the trigger event and on its predecessors
     (`PREDECESSORS`): `BufReadPost` ← `BufReadPre`; `FileType` ←
     `BufReadPre`, `BufNewFile`, `BufReadPost`; `BufEnter` ← those three
     plus `FileType`. Any other event has no predecessors.
   - After the load, `replay.after_load` fires each of those events once
     per augroup that is *not* in the snapshot, with
     `exec_autocmds(..., { group = ... })`. Those are the handlers the
     plugin just registered. Neovim does not run an autocmd added while
     its event is firing, so they would otherwise miss it.
   - The trigger event is always fired to the new groups. A predecessor is
     fired only if it already ran (or is running) for the buffer. Events
     still to come (`BufReadPost` after a `BufReadPre` load) are left to
     Neovim.
   - Groups in the snapshot already saw the event and are never fired
     again. Autocmds without a group are never replayed. Recursion is
     capped by `MAX_REPLAY_DEPTH = 2`.

## Flow 3: event tracking and replay

- The tracker records `BufReadPre`, `BufReadPost`, `BufNewFile`, `BufEnter`
  and `FileType` in `fired_events[buf][event]`. It also marks every augroup
  that existed at that moment in `fired_groups[buf][event][group]`. Both tables are
  pruned on `BufWipeout`.
- The augroup, not the event, is the unit of "already ran". An augroup
  registered after its event fired has not seen that event and still gets
  replayed. This is the `nvim <file>` case: the read events fire before
  `VeryLazy`, which is when the UI plugins register their triggers.
- `replay_for_buffer(buf)` is the public version of the replay. For an
  existing file it re-fires `BufReadPre` and `BufReadPost`, for a new
  buffer `BufNewFile`. In both cases it then re-fires `BufEnter` and
  `FileType`, scoped to each pending augroup.

## Flow 4: builds

- **Marker:** `stdpath('state')/resonance/builds/<name>` holds the commit the
  plugin was last built at. The commit is read from the git files
  (`utils.get_local_hash`), with no subprocess. The marker never goes in
  the plugin's own directory.
- **When a build runs:** `check_and_build` runs at load and on
  `PackChanged` (`install` and `update`). It builds when the commit differs
  from the marker. `PackChangedPre` (`update` and `delete`) cancels any
  pending or running build for that plugin cleanly (killing the child
  process, closing async tasks, releasing the lock, closing progress
  accounting, settling waiters without a failure toast, and resetting
  build state) before `vim.pack` mutates or deletes the directory.
  Uninstalling a plugin from the panel or via `PackChanged` (`delete`)
  deletes its marker.
- **State:** a build goes `pending → running → ok | failed`. Only the exit
  code decides the result, and the stdout/stderr tail is kept.
- **Timeouts:** the hard timeout kills a build at 10 min
  (`builds.HARD_TIMEOUT_MS`).
- **Locks:** lock files in `stdpath('state')/resonance/locks` hold a PID
  and are checked for liveness. They stop two Neovim sessions from building
  the same plugin at once.
- **One build at a time:** `run_build` joins a build that is already
  running or pending instead of starting another.

## Flow 5: the panel

- **Open:** `scanner.get_info()` returns the plugins as parallel arrays
  (SoA, indexed `1..total`), built from `pack.get(nil, { info = false })` plus the plugins
  disabled by `cond`. Once `registry.verylazy_fired` is true, it also flags
  orphans: inactive `vim.pack` plugins absent from `registry.specs`,
  `registry.disabled_plugins`, and every spec's `dependencies`.
- **Commit and URL columns:** a first pass takes them from the same cheap
  `pack.get`. The rest are filled in chunks of 11 on `vim.defer_fn`.
- **Expanding a row:** the branches and tags for that one plugin are
  fetched with `info = true` inside a cancellable `vim.async` task. Closing
  the panel (`BufWipeout` on its buffer) cancels the task.
- **`r` (check for updates):** runs `git fetch` for every plugin, at most
  `resonate.concurrency` at once (default 2 × CPU threads, like vim.pack;
  a new `async.semaphore` per check, set by `actions.configure()` from
  `open_ui()`). It then makes one
  `pack.get(nil, { info = true })` call to get `rev_to`, and runs
  `git log rev..rev_to` for each plugin that has an update. Every git
  process of the panel gets `utils.git_env()`, the environment without
  `GIT_DIR`, `GIT_WORK_TREE` and `GIT_INDEX_FILE`.
- **Rendering:** `render()` rebuilds the whole buffer from module-level
  tables that are reused across renders (`table.clear`). The spinner
  rewrites only its own line every 100 ms (and as each fetch completes),
  showing fetch progress (`done/total`) while Resonating.

## Flow 6: `import(mod)` (opt-in)

- `init.import()` requires `scandir.lua` on first call; `setup()` and
  `load()` never do.
- `scan()` lists the top level of `<root>/<mod>/` with `fs_scandir`: `*.lua`
  files, plus folders with an `init.lua` that were not passed to
  `import()` themselves. The list is sorted, since scandir order depends
  on the filesystem.
- Every module is `require`d under `pcall` first; the returned specs are
  collected, sorted by `priority` (stable on file order), copied without
  `priority`, and passed one by one to the public `load()` under `pcall`.
  Failures go to `opts.on_error` or `utils.notify`.
- It touches no loader internals, so the registry/loader split is
  unchanged: `import()` is just a loop over `load()`.

## Things that bite

- **`vim.pack` is loaded lazily.** Go through `utils.get_pack()`. A raw
  `false` means the user disabled it on purpose.
- **Fast-event contexts** (libuv callbacks, `vim.system` callbacks): use
  `utils.notify` and `vim.schedule` there, never direct `vim.notify` or
  `nvim_*` calls.
- **A trigger pattern can be a list.** Join it before showing it.
- **Tests run against the installed copy.** Sync it first (`AGENTS.md` §4).
  `pack_integration_spec` installs real plugins into a temporary
  `XDG_DATA_HOME`.
