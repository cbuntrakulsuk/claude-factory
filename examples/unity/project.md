# Factory project file (Unity example)

<!--
An example for a Unity project driven through the Unity CLI (`unity` on PATH, Editor open on the project).
Copy it to .factory/project.md and replace the folders, scene path, known failures and Who checks with your own.
-->

## About

A multiplayer Unity game. Players are the people who check the work.

## Where things live

- Shared gameplay helpers (math, timers, pooling) -> `Assets/Scripts/Common/`
- Game rules, scoring and missions -> `Assets/Scripts/Rules/`
- Networking and sync -> `Assets/Scripts/Net/`
- UI screens and widgets -> `Assets/Scripts/UI/`
- Editor tools -> `Assets/Editor/`
- Tests -> `Assets/Tests/`

## Preflight

- `unity status` shows the Editor connected to this project (the tester needs it).

## Checks

- Recompile: `unity command script recompile`, then repeat `unity command script recompile_status` until
  it says `completed`. A command sent mid-reload fails with "Invalid response format"; wait and retry.
- EditMode tests for what you changed: `unity command test run --mode editor --timeout 600 --filter <TestClass>
  --result-only` (a few seconds). The full suite (same command without `--filter`, about 90 s) is run by
  the factory after each step, so don't run it yourself.
- Console errors: `unity command console get --level error --tail 50`.

## Testing

Drive the Editor with the Unity CLI from the repository root
(`unity command --query <term> --detail full --json` lists any command's parameters).

- **Recompile first**, as under Checks.
- **EditMode tests**: as under Checks. Known failures to ignore: <list test names here>.
- **Play mode**: `unity command scene open --path Assets/Scenes/<Main>.unity`, then
  `unity command editor.playmode start`. Check it is running by reading `Time.frameCount` twice with eval.
  Always finish with `unity command editor.playmode stop`.
- **Read or change game state**: `unity command eval '<C# body>' --result-only` (30 s limit, top-level
  `await` works).
- **Look at the screen**: `unity command capture game_view --output-path .factory/runs/<ticket>/<step>.png`,
  then Read the PNG.

Never open a menu item or do anything that could raise a "save modified scenes" dialog: it blocks the
Editor until a person clicks it. Anything needing a host and a client together is NEEDS HUMAN.

## Review

Standards:
- CLAUDE.md

Leave out of the diff:
- `*.unity`, `*.prefab`, `*.asset`, `*.meta`, `*.mat`, `*.anim`, `*.controller` (serialized YAML)

## Who checks

- `solo`: one player
- `host + client`: two players, one hosting

## Docs

none

## Orchestrator-owned files

none
