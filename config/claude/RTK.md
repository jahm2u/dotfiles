# RTK (token-optimized CLI proxy)

A Claude Code hook rewrites shell commands through `rtk` on its own (`git status` becomes
`rtk git status`); nothing to do. `rtk proxy <cmd>` runs a command unfiltered when the filtered
output hides what you need. `rtk gain` shows the savings; if it fails, the wrong `rtk` is installed.
