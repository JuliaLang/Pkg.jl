# **2.** Getting Started

What follows is a quick overview of the basic features of Pkg.
It should help new users become familiar with basic Pkg features such as adding and removing packages and
working with environments.

!!! note
    Some Pkg output is omitted in this section in order to keep this basic guide focused.
    This will help maintain a good pace and not get bogged down in details.
    If you require more details, refer to subsequent sections of the Pkg manual.

!!! note
    This guide uses the Pkg REPL to execute Pkg commands.
    For non-interactive use, we recommend the Pkg API.
    The Pkg API is fully documented in the [API Reference](@ref) section of the Pkg documentation.
## Basic Usage

Pkg comes with a REPL.
Enter the Pkg REPL by pressing `]` from the Julia REPL.
To get back to the Julia REPL, press `Ctrl+C` or backspace (when the REPL cursor is at the beginning of the input).

Upon entering the Pkg REPL, you should see the following prompt:

```julia-repl
(@v{{VERSION}}) pkg>
```

To add a package, use `add`:

```julia-repl
(@v{{VERSION}}) pkg> add Example
   Resolving package versions...
   Installed Example ─ v0.5.5
    Updating `~/.julia/environments/v{{VERSION}}/Project.toml`
  [7876af07] + Example v0.5.5
    Updating `~/.julia/environments/v{{VERSION}}/Manifest.toml`
  [7876af07] + Example v0.5.5
Precompiling packages...
  1 dependency successfully precompiled in 0 seconds
```

After the package is installed, it can be loaded into the Julia session:

```julia-repl
julia> import Example

julia> Example.hello("friend")
"Hello, friend"
```

We can also specify multiple packages at once to install:

```julia-repl
(@v{{VERSION}}) pkg> add JSON StaticArrays
```

The `status` command (or the shorter `st` command) can be used to see installed packages.

```julia-repl
(@v{{VERSION}}) pkg> st
Status `~/.julia/environments/v{{VERSION}}/Project.toml`
  [7876af07] Example v0.5.5
  [682c06a0] JSON v1.13.4
  [90137ffa] StaticArrays v1.9.25
```

!!! note
    Some Pkg REPL commands have a short and a long version of the command, for example `status` and `st`.

To remove packages, use `rm` (or `remove`):

```julia-repl
(@v{{VERSION}}) pkg> rm JSON StaticArrays
```

Use `up` (or `update`) to update the installed packages

```julia-repl
(@v{{VERSION}}) pkg> up
```

If you have been following this guide it is likely that the packages installed are at the latest version
so `up` will not do anything. Below we show the status output in the case where we deliberately have installed
an old version of the Example package and then upgrade it:

```julia-repl
(@v{{VERSION}}) pkg> st
Status `~/.julia/environments/v{{VERSION}}/Project.toml`
⌃ [7876af07] Example v0.5.1
Info Packages marked with ⌃ have new versions available. Use `status --outdated` to see which of them an update upgrades and what holds the others back.

(@v{{VERSION}}) pkg> up
    Updating `~/.julia/environments/v{{VERSION}}/Project.toml`
  [7876af07] ↑ Example v0.5.1 ⇒ v0.5.5
    Updating `~/.julia/environments/v{{VERSION}}/Manifest.toml`
  [7876af07] ↑ Example v0.5.1 ⇒ v0.5.5
```

We can see that the status output tells us that there is a newer version available and that `up` upgrades the package.

For more information about managing packages, see the [Managing Packages](@ref Managing-Packages) section of the documentation.


## Getting Started with Environments

Up to this point, we have covered basic package management: adding, updating, and removing packages.

You may have noticed the `(@v{{VERSION}})` in the REPL prompt.
This lets us know that `v{{VERSION}}` is the **active environment**.
Different environments can have totally different packages and versions installed from another environment.
The active environment is the environment that will be modified by Pkg commands such as `add`, `rm` and `update`.

Let's set up a new environment so we may experiment.
To set the active environment, use `activate`:

```julia-repl
(@v{{VERSION}}) pkg> activate tutorial
  Activating new project at `~/tutorial`
```

Pkg lets us know we are creating a new environment and that this environment
will be stored in the `~/tutorial` directory. The path to the environment
is created relative to the current working directory of the REPL.

Pkg has also updated the REPL prompt in order to reflect the new
active environment:

```julia-repl
(tutorial) pkg>
```

We can ask for information about the active environment by using `status`:

```julia-repl
(tutorial) pkg> status
Status `~/tutorial/Project.toml` (empty project)
```

`~/tutorial/Project.toml` is the location of the active environment's **project file**.
A project file is a [TOML](https://toml.io/en/) file where Pkg stores the packages that have been explicitly installed.
Notice this new environment is empty.
Let us add some packages and observe:

```julia-repl
(tutorial) pkg> add Example JSON
...

(tutorial) pkg> status
Status `~/tutorial/Project.toml`
  [7876af07] Example v0.5.5
  [682c06a0] JSON v1.13.4
```

We can see that the `tutorial` environment now contains `Example` and `JSON`.

!!! note
    If you have the same
    package (at the same version) installed in multiple environments, the package
    will only be downloaded and stored on the hard drive once. This makes environments
    very lightweight and effectively free to create. Using only the default
    environment with a huge number of packages in it is a common beginners mistake in
    Julia. Learning how to use environments effectively will improve your experience with
    Julia packages.

When you're done working in a specific environment and want to return to the default environment, use `activate` with no arguments:

```julia-repl
(tutorial) pkg> activate
  Activating project at `~/.julia/environments/v{{VERSION}}`

(@v{{VERSION}}) pkg>
```

This returns you to the default `@v{{VERSION}}` environment. There is no separate "deactivate" command—`activate` with no arguments serves this purpose.

For more information about environments, see the [Working with Environments](@ref Working-with-Environments) section of the documentation.

## Which commands do I need?

Press `]` at the Julia prompt and follow one branch in the Pkg REPL.
For an existing project, start Julia in the directory containing its `Project.toml`.

```text
                  What are you working on?
                 ┌───────────┴───────────┐
          A new project          A project you cloned
                 │                       │
          activate tutorial          activate .
                 │                       │
            add Example              instantiate
                 │                       │
                 └───────────┬───────────┘
                           status
```

`add Example` records a new dependency in the active project.
`instantiate` installs the project's dependencies, using the versions in
`Manifest.toml` when present. In either case, `status` shows the project's
direct dependencies.

## Asking for Help

If you are ever stuck, you can ask `Pkg` for help:

```julia-repl
(@v{{VERSION}}) pkg> ?
```

You should see a list of available commands along with short descriptions.
You can ask for more detailed help by specifying a command:

```julia-repl
(@v{{VERSION}}) pkg> ?develop
```

This guide should help you get started with `Pkg`.
`Pkg` has much more to offer in terms of powerful package management.
For more advanced topics, see [Managing Packages](@ref Managing-Packages), [Working with Environments](@ref Working-with-Environments), and [Creating Packages](@ref creating-packages-tutorial).
