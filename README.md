# termi-plugins

Plugins for the terminal termi, and the index of plugins by other people.

termi is not released yet, so for now this is of use only to those who build
it themselves.

## The plugins

| Name | What it does | What it asks for |
| --- | --- | --- |
| [tm](plugins/tm) | Tasks of the tracker `tm` beside the panes: what waits for you, a review read and accepted or sent back, a question answered, who is at work on what, an agent started on a task | the lists of panes, making panes, running `tm` |
| [swarm](plugins/swarm) | Several coding agents on one goal: one divides the work, others do it in worktrees of their own, each role with the agent and the model you choose; a board, the members and a graph of who wrote to whom | starting your coding agents with words of its own |

```sh
termi plugin add tm
termi plugin add swarm
```

or "Add a plugin" in the app's settings, under Plugins. termi shows what a
plugin asks for before it is turned on, and updates nothing by itself.

## What a plugin is

A folder with a `plugin.json` and Lua 5.4. It runs in a sandboxed process of
its own, by the package [lua_plugins](https://pub.dev/packages/lua_plugins),
and may do only what the person allowed it.

## The index

`index.json` names each plugin by its id. One of this repository is given by
its folder:

```json
{"id": "tm", "path": "plugins/tm"}
```

One of another repository is given by its address over `https` and the commit
in full, with `path` where it is not the whole repository:

```json
{
  "id": "ports",
  "repository": "https://example.org/you/ports",
  "commit": "0123456789abcdef0123456789abcdef01234567"
}
```

A plugin gets in, and moves to a newer commit, by a pull request that changes
this file. `termi plugin check <folder>` says beforehand whether termi takes it
and runs its tests.

## Licence

MIT, see [LICENSE](LICENSE). A plugin of another repository has its own.
