# QUE - Quick Unreal Engine Project Manager

QUE (Quick UE) is a single-file PowerShell solution for managing Unreal Engine 5.7 and 5.8 projects with Git, GitLFS, and SyncThing integration. It works with GitHub and with self-hosted Forgejo/Gitea servers.

This is the template repo for generating a new project. A copy of the que script in the generated repo is used to manage copies of that repo.

## Features

- **Single-file architecture**: No modules, no dependencies on external files
- **Fast, Cheap Clones**: Clones in a workspace share LFS depot
- **Fast, Cheap Bootstrapping**: SyncThing shares raw assets and bypasses remote LFS servers
- **Batteries Included**: Completely self-contained with built-in commands to build and package UE projects

## Getting Started

### Prerequisites

- Windows 10/11
- PowerShell 5.1 or later
- An account on GitHub **or** on a Forgejo/Gitea server, with an access token (see below)

### Create a New UE 5.7 Project

1. Create an empty directory for your workspace
2. Run this command in PowerShell:

```powershell
Set-ExecutionPolicy Bypass -Scope Process -Force; [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor 3072; iex ($queScript = (iwr -useb ($queUrl = "https://raw.githubusercontent.com/karlgluck/que/main/que57.ps1")).Content)
```

For a UE 5.8 project, use `que58.ps1` in place of `que57.ps1` in the URL. It is the same tool with the UE 5.8 toolchain (Visual Studio 2022 Build Tools with MSVC 14.44). Both generate the same project script, `que-project.ps1`, which records the engine version inside it.

3. Follow the prompts to:
   - Choose the git host (press Enter for GitHub, or type your Forgejo/Gitea hostname)
   - Enter your access token (typed hidden; it is stored encrypted in the workspace and in Windows Credential Manager)
   - Specify repository name
   - Install dependencies (Git, GitLFS, SyncThing, Visual Studio, etc.)
   - Install Unreal Engine 5.7 via the Epic Games Launcher (setup opens it if the engine is missing)

4. Create your Unreal project inside the clone directory


## Workspace Structure

```
workspace-root/
+-- .que/                    # Workspace metadata
+-- sync/                    # SyncThing-managed folders
|   +-- git-lfs/lfs/         # Shared LFS storage
|   +-- depot/               # Shared asset depot
+-- env/                     # Environment data (PAT, SyncThing)
+-- repo/                    # Repository clones
|   +-- kauilani/            # Clone directory (random Hawaiian-sounding name)
|       +-- que-project.ps1  # Project management script
|       +-- ProjectName/     # Unreal project
+-- open-kauilani.lnk        # Shortcut to launch clone
```

## Management Commands

Once your workspace is set up, launch the management terminal using the shortcut or by running `que-project.ps1`, then type `que <command>`. Commands tab-complete, and `que help` prints this list.

**Unreal Engine**

| Command | What it does |
| --- | --- |
| `que open` | Generate project files, build, and launch the editor |
| `que build` | Build the editor target |
| `que clean` | Delete intermediate files for a full rebuild |
| `que package` | Package standalone client and server builds |
| `que deps` | Install or repair prerequisites. If Visual Studio Build Tools is installed but lacks the MSVC toolchain this engine version builds with, it updates Build Tools and adds it. It also checks for the Unreal Engine version and opens the Epic Games Launcher if it is missing. |

**Workspace**

| Command | What it does |
| --- | --- |
| `que info` | Show workspace and clone information |
| `que syncthing` | Open the SyncThing web UI |
| `que lfs` | Replace Git LFS pointer files with their content, taking objects from the workspace's shared store, SyncThing and origin, in that order. `new` and `clone` do this themselves; run it by hand when a clone still reports pointer files, or after a teammate accepts a new machine in SyncThing. |

**Clones and work branches** (see [Clone and branch names](#clone-and-branch-names))

| Command | What it does |
| --- | --- |
| `que new [name]` | Create a new clone from `origin/main` on `que/<you>/<name>` (a random name if you give none) |
| `que clone [name]` | Duplicate the current clone's state into a new clone on `que/<you>/<name>` |
| `que load <branch>` | Load `que/<you>/<branch>` or `que/<owner>/<branch>` into a clone, reusing one that already has it |
| `que import <branch>` | Merge `origin/que/<you>/<branch>` or `que/<owner>/<branch>` into the current branch |
| `que update` | Merge the latest `origin/main` into the current branch |
| `que rename <branch>` | Rename the current work branch to `que/<you>/<branch>` |
| `que reset` | Stash changes and reset the clone to `origin/main` |
| `que save` | Commit everything and back up the current branch (see below) |
| `que publish [tag]` | Run the repository's push checks, merge into main through a pull request, and tag it (`lkg` by default; see below) |

**Session**

| Command | What it does |
| --- | --- |
| `que help` | Show the command list |
| `que exit` | Close the QUE session |

## Saving and publishing

- **save** commits everything in the clone and pushes the work branch as a backup. The push skips the repository's git push hooks (`--no-verify`), so checks meant for work going to main, such as a review gate, don't stand in the way of a backup. que uploads the branch's Git LFS objects itself, which the skipped hook would otherwise have done.
- **publish** saves, then runs the repository's `pre-push` hook on the branch the same way `git push` would. It stops there if the hook refuses. Otherwise it opens a pull request from the branch into main (or reuses the open one) and merges it on the git host as a merge commit. Then it backs up all LFS objects and moves the tag (`lkg` by default) to the new main. It never merges main into your branch itself, so a publish adds no commit of its own. If the host can't merge (a conflict, or a required approval), publish leaves the pull request open and prints its link. Run `que update` to merge main and resolve the conflict, then publish again.

## SyncThing on a new machine

SyncThing only syncs between machines that have accepted each other. When a new machine joins, que adds every teammate's device listed in the project script, but nothing syncs until a teammate accepts the new machine in their SyncThing. Until then que does not pretend the LFS folder is in sync:

- On the first run, que prints the new machine's device ID and name and the two folders to accept, and a fixed line an agent running que can detect: `que: waiting for Syncthing accept, device <id>`. It then waits (15 minutes by default) for a teammate to accept. Press any key to stop waiting and take LFS files from origin. After a late accept, `que lfs` fills in the rest from SyncThing.
- Set `QUE_SYNCTHING_ACCEPT_WAIT` to the number of seconds to wait; `0` keeps the old behaviour of not waiting. Sessions without interactive input, such as an agent running que, don't wait unless it is set.
- If teammates have connected before but none is online, que says so and carries on; ordinary pulls never wait for machines that are switched off.
- Teammates rarely need to click anything: que adds the devices in the committed project script when it starts and after `que update` or `que import`, which is the same as accepting them. So once the new machine's ID is committed (que adds it to the project script and asks you to commit it), the next `que update` on any teammate's machine accepts it.

## Clone and branch names

Each clone works on its own branch, `que/<login>/<name>`, where `<login>` is your login on the git host. On a shared repository the branch list then shows whose branches are whose. The clone's folder is `repo/<name>`, without the login:

| You type (as `karl`) | Work branch | Folder |
| --- | --- | --- |
| `que new` | `que/karl/kauilani` (random name) | `repo/kauilani` |
| `que clone aurelia` or `que clone karl/aurelia` | `que/karl/aurelia` | `repo/aurelia` |
| `que load gaston/foo` | `que/gaston/foo` | `repo/gaston-foo` |
| `que load que/whuhaau` | `que/whuhaau` (typed with `que/`, taken as written) | `repo/whuhaau` |

A bare name passed to `load` or `import` means your own branch. If only an older `que/<name>` branch exists on origin, it means that one.

The branch a clone is on is its work branch. QUE never moves a clone off a branch you chose, whether that is your own, someone else's you loaded or one you renamed. `publish` switches back to the branch it published. Only a clone on `main` (for example after `reset`) is moved, to `que/<login>/<folder>`. A clone still on the older default `que/<folder>` is renamed locally to `que/<login>/<folder>` the first time a session opens or a command runs with no uncommitted changes. The old branch on origin is left alone.

## Regenerating the project script in an existing workspace

To pick up a newer version of QUE in an existing clone, dot-source the generator and point it at the clone:

```powershell
. .\que57.ps1; Update-QueRepoScript -CloneRoot C:\path\to\workspace\repo\kauilani
```

This rewrites the clone's `que-project.ps1` from the generator. It keeps the owner, repository and host from the workspace's `.que` folder and the SyncThing devices from the clone's current project script. It does not commit anything: review the change with `git diff`, then commit and push it.

Clones made before the project script was renamed have a versioned script such as `que57-project.ps1`. `Update-QueRepoScript` replaces it with a small stub, so the existing shortcuts and join one-liners keep working. The first time a teammate opens the stub after pulling, it copies older workspace files to their current names (`.que\gh-*` to `.que\forge-*`, `env\github\pat.dat` to `env\forge\token.dat`), points the workspace's shortcut at `que-project.ps1` and then opens it. An old join one-liner fetches `que-project.ps1` instead.

## Unreal Engine and the Epic Games Launcher

Install the engine through the Epic Games Launcher; where it puts the engine depends on the launcher version, and que finds it either way. It looks, in order, in the newer launcher's install list (`installations.jsonl` in its per-user app data folder), the per-user engine registry key (`HKCU\SOFTWARE\Epic Games\Unreal Engine\Builds`, which also lists source builds), the machine-wide key the older launcher wrote, and the older launcher's `LauncherInstalled.dat`. It finds the launcher itself through its registered `com.epicgames.launcher` handler, the newer launcher's per-user folder, or the older launcher's install paths.

## Using a self-hosted Forgejo or Gitea server

QUE never hardcodes a hostname. The host is taken from the URL the script was fetched from, or from the prompt when you create a new project with the GitHub one-liner above. Everything else (repository creation, clone URLs, credential storage, LFS) follows from that.

- **New project:** run the one-liner above and answer the `Enter git host` prompt with your server's hostname, e.g. `forge.example.com`.
- **Joining a project:** the project's README carries a one-liner that already points at the right server; just run it.
- **Hosting `que` on your own server too (optional):** mirror this repo there and bootstrap from `https://forge.example.com/OWNER/que/raw/branch/main/que57.ps1` instead. The host is then detected and the prompt defaults to it.

The generated `que-project.ps1` and each workspace's `.que/forge-host` remember the host, so existing workspaces keep working; a workspace without the file defaults to GitHub.

## Creating an access token

Only the person who *creates* a project needs repository-creation rights; people joining need read/write on repositories.

**GitHub**

1. Go to https://github.com/settings/tokens
2. Click "Generate new token (classic)"
3. Select scopes: `repo` (all), `workflow`
4. Generate and copy the token
5. Store it securely - you'll need it for workspace setup

**Forgejo / Gitea**

1. Go to `https://<your host>/user/settings/applications`
2. Generate a new token with scopes `write:repository` and `read:user`; add `write:user` if you will create repositories with QUE (the person starting a project needs it, people joining do not)
3. If the server requires two-factor auth, sign in on the website and enroll it first - tokens only work after that

**Where QUE finds the token later**

QUE keeps the token encrypted in `env\forge\token.dat`, which only the Windows user and machine that wrote it can read. When that file is missing, unreadable (for example a workspace copied from another machine) or its token is rejected, QUE uses the `QUE_FORGE_TOKEN` environment variable, then the credential git stores for the host in Windows Credential Manager, and saves the one that works back to `token.dat`.

## Testing QUE

`Test-Que.ps1` runs QUE end to end: it creates a test repository on the git host, builds two workspaces with their own SyncThing instances in a temp folder, checks LFS, SyncThing sync and the work-branch commands, then deletes everything it made.

```powershell
.\Test-Que.ps1 -QueScript .\que58.ps1 -ForgeHost forge.example.com -AutoApprove
```

It needs a token that can create and delete repositories (GitHub: `repo`; Forgejo/Gitea: `write:repository` and `write:user`). It takes `-Token`, then `QUE_TEST_TOKEN`, then `QUE_FORGE_TOKEN`, then the token git already stores for the host in Windows Credential Manager, and only then prompts. The test repository is `test-que-demo-repo` under the token's account; with `-AutoApprove` an existing repository of that name is deleted first.

## License

MIT License - Feel free to fork and customize for your projects!
