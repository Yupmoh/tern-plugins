# Tern plugins

Plugins for [Tern](https://stencil.so/tern).

| Plugin | What it does |
| --- | --- |
| [Kai](kai) | A workspaces sidebar: every session as a card with its agents, files, git changes and branches, plus live agent state |
| [CI](ci) | GitHub Actions runs as a native tab: runs, jobs and steps update live, and job logs open in place, running ones included |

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
```

Add `--force` to update an installed copy.

CI uses the GitHub CLI's sign-in (`gh auth login`). Live logs of running jobs also need Tern's browser signed in to github.com. It shows four In-Spades repositories by default. Set others with the kv key `repos`, a list of `owner/name`.

## Releasing

`./release.sh <plugin> <X.Y.Z>` sets the version in `<plugin>/plugin.toml`, commits it and tags `<plugin>-vX.Y.Z`. Then `git push && git push --tags`.

## License

[MIT](LICENSE)
