# Tern plugins

Plugins for [Tern](https://stencil.so/tern).

| Plugin | What it does |
| --- | --- |
| [Kai](kai) | A workspaces sidebar: every session as a card with its agents, files, git changes and branches, plus live agent state |
| [CI](ci) | GitHub Actions runs as a native tab: runs, jobs and steps update live, and job logs open in place, running ones included |
| [Commits](commits) | Every repo under a folder in one commit list: nested clones and submodules, newest first, with what is not pulled or not pushed yet, each commit's diff, and a jump into Tern's Git view |

![Kai in a Tern window](kai/docs/images/hero.png)

<table>
  <tr>
    <td align="center"><img src="kai/docs/images/sidebar.png" width="260" alt="Agents"><br><b>Agents</b><br>Live state per pane: working, running, failed</td>
    <td align="center"><img src="kai/docs/images/changes.png" width="260" alt="Changes"><br><b>Changes</b><br>Unstaged and staged files, stage from the menu</td>
    <td align="center"><img src="kai/docs/images/files.png" width="260" alt="Files"><br><b>Files</b><br>The workspace folder as a tree</td>
  </tr>
  <tr>
    <td align="center"><img src="kai/docs/images/monorepo.png" width="260" alt="Monorepo"><br><b>Monorepos</b><br>Nested repos and submodules, grouped</td>
    <td align="center"><img src="kai/docs/images/refs.png" width="260" alt="Refs"><br><b>Refs</b><br>Branches per repo, ahead and behind</td>
    <td align="center"><img src="kai/docs/images/hosts.png" width="260" alt="Hosts"><br><b>Hosts</b><br>One foldable section per machine</td>
  </tr>
</table>

## Install

```sh
tern plugin install github.com/Yupmoh/tern-plugins/kai
tern plugin install github.com/Yupmoh/tern-plugins/ci
tern plugin install github.com/Yupmoh/tern-plugins/commits
```

Add `--force` to update an installed copy.

On Windows, CI and Commits need [Git for Windows](https://gitforwindows.org) in its default folder.

### CI

**Open CI runs** in the palette opens it in a tab. It shows the GitHub repos under the tab's folder that have workflow runs: the repo you are in and every repo nested in it, or every repo in a plain folder of clones. Among several repos, those you cannot push to and those GitHub no longer has under the cloned name are left out. **CI settings** in the palette picks a fixed list of `owner/name` instead, how often a running repo is polled, and whether finished runs toast.

It signs in with the GitHub CLI (`gh auth login`). Live logs of running jobs also need macOS and Tern's browser signed in to github.com; elsewhere a job's log opens once it ends. Nothing is stored outside Tern.

### Commits

**Open all commits** in the palette opens it in a tab, for the outermost repo holding the tab's folder and every repo nested in it, or for every repo in a plain folder of clones. It looks like Tern's own git view: the picker at the top left (or `p`) shows one repo with its branches and merges, or all of them with a lane each. **Commits settings** in the palette sets how often the repos are read (at most once every 2 seconds per repo), how many commits each shows, how deep to look for nested repos, which folders to skip and which repos to hide.

It reads the repos with local git. Only two things go online: **Fetch**, and the authors' pictures, which come from GitHub (through the GitHub CLI's sign-in) or Gravatar and are kept for a week.

## Releasing

`./release.sh <plugin> <X.Y.Z>` sets the version in `<plugin>/plugin.toml`, commits it and tags `<plugin>-vX.Y.Z`. Then `git push && git push --tags`.

## License

[MIT](LICENSE)
