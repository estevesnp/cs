# cs

cli tool for searching and opening projects in tmux

## dependencies

- [zig](https://ziglang.org/) 0.17.1 - for compiling `cs`
- [tmux](https://github.com/tmux/tmux) - for opening projects in a new tmux session

The CLI uses [libvaxis](https://github.com/rockorager/libvaxis) for its built-in
picker. Type to filter paths, use ↑/↓ or Ctrl-P/Ctrl-N to move, Enter to select,
and Esc or Ctrl-C to cancel. Matches in project names rank ahead of matches in
parent directories. Previews display plain text in terminals at least 48 columns
wide. Use an unquoted `{}` in the preview command for the selected path.

## installation

1. clone repository

```sh
git clone https://github.com/estevesnp/cs.git
```

2. build `cs`

```sh
zig build -Doptimize=ReleaseSafe
```

3. add executable to PATH. default build path is `path/to/repo/zig-out/bin/cs`
   - build path can be overwritten by using the `-p` flag, like `zig build -Doptimize=ReleaseSafe -p ~/.local/bin`

## cswalk

the main search functionality is also exposed as a lib, both through zig and C ffi

### zig lib

first fetch the dependency:

```sh
zig fetch --save git+https://github.com/estevesnp/cs
```

then in your build.zig:

```zig
const cs = b.dependency("cs", .{
    .target = target,
    .optimize = optimize,
});
exe.root_module.addImport("cswalk", cs.module("cswalk"));
```

example usage:

```zig
const std = @import("std");
const Io = std.Io;
const cs = @import("cswalk");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    const roots = &.{ "/home/estevesnp/work", "/home/estevesnp/pers" };
    const opts: cs.SearchOpts = .{
        .reporter = .stderr,
        .max_depth = 10,
        .project_markers = &.{ ".git", ".csm" },
    };

    var projects = try cs.searchProjects(gpa, io, roots, opts);
    defer cs.freeProjects(gpa, &projects);

    std.debug.print("found projects:\n", .{});
    for (projects.keys()) |project| {
        std.debug.print("- {s}\n", .{project});
    }
}
```

### c lib

to build the lib (output is in zig-out/lib):

```sh
zig build lib -Doptimize=ReleaseSafe
```

the header file for the lib is [cswalk.h](./src/walk/ffi/include/cswalk.h)

example usage:

```c
#include "cswalk.h"
#include <stdio.h>

int main() {
    char *roots[] = {"/home/estevesnp/work", "/home/estevesnp/pers"};
    uint32_t count = sizeof(roots) / sizeof(*roots);

    CsSearchOpts opts = {
        .max_depth = 10,
        .enable_logging = true,
    };

    CsSearchResult result = cs_search_projects(roots, count, opts);
    if (!result.ok) {
        // even on failure, the result should be freed
        cs_free_projects(result.handle);
        return 1;
    }

    printf("found projects:\n");
    for (int i = 0; i < result.count; i++) {
        printf("- %s\n", result.paths[i]);
    }

    cs_free_projects(result.handle);
    return 0;
}
```

## neovim plugin

a neovim plugin to search and switch between projects is also available, by
taking advantage of the `cswalk` lib. you will need `zig` in your path in order
to compile the lib when first loading the plugin.

example configuration:

```lua
vim.api.nvim_create_autocmd("PackChanged", {
  callback = function(ev)
    local name, kind = ev.data.spec.name, ev.data.kind
    if name == "cs" and (kind == "install" or kind == "update") then
      if not ev.data.active then
        vim.cmd.packadd("cs")
      end
      require("cs.lib.build").build_cswalk(true)
    end
  end,
})

vim.pack.add({
  "https://github.com/ibhagwan/fzf-lua", -- needed for picker
  "https://github.com/estevesnp/cs",
})

-- example keybinds
vim.keymap.set("n", "<leader>cs", function()
  require("cs").search_projects()
end, { desc = "open project" })

vim.keymap.set("n", "<leader>cv", function()
  require("cs").search_projects({ action = "vsplit" })
end, { desc = "open project in new vsplit" })

vim.keymap.set("n", "<leader>ct", function()
  require("cs").search_projects({ action = "tab" })
end, { desc = "open project in new tab" })
```

if no options are passed in, we first attempt to fetch the config from the
`cs env --full` command, with a fallback to a set of default options.

these default options can be overwritten via `require("cs").setup`.

NOTE: these are the default options. if you don't want to change them, there is
no need to call `require("cs").setup`.

```lua
require("cs").setup({
  preview = jit.os == "Windows" and "dir {}" or "ls {}",
  roots = {},
  markers = { ".git", ".jj" },
  continue_on_marker = false,
  max_depth = 5,

  -- options not fetched from `cs env --full`
  action = "open",
  prompt = "choose a project> ",
})
```

## config

the config dir path is `$XDG_CONFIG_HOME/cs` in linux/mac (with a fallback to `$HOME/.config/cs`),
and `%APPDATA%\cs` in windows.

the config path can be overwritten by setting the `CS_CONFIG_PATH` environment variable.

the config consists of two files:

- `config.json` - general config
- `roots.json` - local paths to start checking for projects

example `config.json`:

```json
{
  "markers": [".git", ".jj", ".csm"],
  "preview": "eza {} -a1 --icons",
  "max_depth": 10
}
```

example `roots.json`:

```json
["/home/estevesnp/work", "/home/estevesnp/pers"]
```

to see the full config options, you can look at the `config` property of the
output of `cs env --full`, which contains all default config values

### config schema

optionally, if you have the lsp support for `json-schema`, you can add it to the
config for autocompletes and validation:

```json
{
  "$schema": "https://raw.githubusercontent.com/estevesnp/cs/main/config.schema.json"
}
```

## shell integration

current shell integrations:

- `csd` - cd to chosen project using `cs search --print`
  - the function can be renamed by pasing the `--csd <name>` flag
  - custom flags can be added by passing the `--csd-flags <flags>` flag

### setting up shell integration

- zsh

```zsh
source <(cs shell zsh)
```

- bash

```bash
eval "$(cs shell bash)"
```

- fish

```fish
cs shell fish | source
```

- nushell

```nu
mkdir ($nu.default-config-dir | path join "autoload")
cs shell nu | save -f ($nu.default-config-dir | path join "autoload" "_cs_integration.nu")
```

## tmux integration

here are some useful binds to display a popup window with cs:

```tmux
bind C-o display-popup -E "cs search --session --fullscreen --no-preview"
bind C-w display-popup -E "cs search --window --fullscreen --no-preview"
```

## usage

output of `cs --help`

```
usage: cs [action] [flags]

subcommands:

  search                      search for project
  env                         print config and environment information
  edit                        edit config
  roots                       add or remove paths to roots. accepts alias 'root'
  shell                       print shell integrations
  version                     print version. also accepts --version and -v
  help                        print this message. also accepts --help and -h

search:

  description: search for projects from configured roots

  usage: cs [search] [flags] [project]

  arguments:
    project                   query to pre-fill picker. if it has an exact match
                              to any project, instantly selects it

  flags:
    -s, --strategy <strat>    strategy for how to search for projects.
                              concurrent: search for projects and attempt to
                                          match while also displaying paths
                                          inside the picker
                              blocking:   first search for projects and then
                                          open the picker if no match is found
                              the option can be chosen directly, e.g. --blocking
                              options: concurrent (default), blocking

    -a, --action <action>     select action to perform on project selection.
                              'list' prints all matches, skipping selection.
                              the option can be chosen directly, e.g. --print
                              options: session, window, print, list

    --match <mode>            how to handle an exact project match for a query.
                              a match is when the query is the same as a project
                              name and it is unique between all found projects.
                              auto:   skip the picker on an exact match
                              ignore: never skip the picker, only pre-fill
                                      its query
                              force:  never open the picker. errors if there is no
                                      exact match
                              options: auto (default), ignore, force

    -r, --root <root> ...     set which roots to search from.
                              can pass multiple roots by repeating the flag.
                              e.g.: cs search -r . -r ../dir

    -m, --marker <mark> ...   set markers to determine when a project was found.
                              can pass multiple markers by repeating the flag.
                              e.g.: cs search -m .git -m build.zig

    -d, --max-depth <depth>   how many directories deep to search for in each
                              root. defaults to 5

    -c, --continue            continue iterating a directory when a marker is
                              found

    --no-continue             stop iterating a directory when a marker is found.
                              opposite of --continue

    -f, --fullscreen          fullscreen the picker window.

    --no-fullscreen           don't fullscreen the picker window.
                              opposite of --fullscreen.

    -p, --preview <preview>   preview to use in the picker. e.g.: 'ls {}'

    --no-preview              equivalent to --preview=''. disables picker preview


env:
  description: display environment information about the program, such as the
               config path, the config itself and what roots are configured
               when searching

  usage: cs env [flags]
    -c, --config <display>    select how to display the config. either display
                              all possible options (full), or only the ones that
                              are configured (partial).
                              the option can be chosen directly, e.g. --full
                              options: partial (default), full


edit:
  description: open the config inside your editor

  usage: cs edit [flags]

  flags:
    -m, --mode                select what to open in the editor.
                              options: config (default), roots, dir (config dir)

    -e, --editor              select what editor to open the config with.
                              if none is provided, defaults to the environment:
                              CS_EDITOR -> VISUAL -> EDITOR


roots:
  description: add or remove the paths that are configured as roots

  usage: cs root[s] [flags] [paths]

  arguments:
    paths                     paths to perform the action on.
                              when adding, paths must always be provided.
                              when removing, paths must be provided unless the
                              --clear flag is provided.

  flags:
    -a, --add                 add the selected paths from roots. default option

    -r, --remove              remove the selected paths from roots

    -c, --clear               remove all paths before performing an action.
                              can be used with 'remove' to clear out all roots

    --no-clear                opposite of --clear


shell:
  description: print shell integrations using cs to embed in scripts

  usage:  cs shell [shell] [flags]

  arguments:
    shell                     shell to print integrations for. if no shell is
                              provided, tries using SHELL from the environment.
                              currently provides the 'csd' function, for
                              changing directories using 'cs'.
                              supported shells: bash, zsh, fish, nu

  flags:
    --csd <name>              rename 'csd' function

    --csd-flags <flags>       flags passed alongside 'cs search --print' on the
                              'csd' function
```
