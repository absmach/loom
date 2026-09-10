# Small local model comparison — 2026-09-10

This records the initial Qwen2.5-Coder experiments. Later Qwen3.5 0.8B and 2B coding checks passed;
see the [current OpenCode check](testing.md#local-opencode-coding-check). The commands and constraints
below describe the earlier runner revision, not its current defaults or the scope of Loom support.

This investigation compares the installed Qwen2.5-Coder 0.5B and 1.5B models with Phi-4 Mini through
the same OpenCode worker. The user explicitly requested these two smaller Qwens after the
[Phi investigation](phi4-debug-2026-09-10.md), with a return to Phi if Qwen works.

## Model identity

| Installed name | Parameters | Quantization | Weight bytes |
| --- | --- | --- | ---: |
| `qwen2.5-coder:0.5b` | 494.03M | Q4_K_M | 397,808,000 |
| `qwen2.5-coder:1.5b` | 1.5B | Q4_K_M | 986,048,576 |
| `phi4-mini:latest` | 3.8B | Q4_K_M | 2,491,874,624 |

The Phi GGUF identifies itself as **Phi 4 Mini Instruct**, with basename `Phi-4` and size label `mini`.
It is not the full-size Phi-4 model. Its internal architecture family is called `phi3`; that is not
evidence that a Phi-3 weight file was selected. Microsoft's
[Phi-4 Mini model card](https://huggingface.co/microsoft/Phi-4-mini-instruct) also uses the `phi3`
architecture family.

Selected weight digests:

- Qwen 0.5B: `sha256:20693aeb02c63304e263a72453b6ab89e1c700a87c6948cac523ac1e6f7cade0`.
- Qwen 1.5B: `sha256:29d8c98fa6b098e200069bfb88b9508dc3e85586d20cba59f8dda9a808165104`.
- Phi: `sha256:3c168af1dea0a414299c7d9077e100ac763370e5a98b3c53801a958a47f0a5db`.

Both installed Qwen manifests select template
`sha256:1e65450c30670713aa47fe23e8b9662bdf4065e81cc8e3cbfaa98924fcc0d320`.
It supports tools and tool results and contains extra instructions requiring tool JSON without prose.
Although its wording initially suggested a local customization, checking the
[published Ollama template](https://ollama.com/library/qwen2.5-coder:1.5b/blobs/1e65450c3067)
confirmed the same digest and content. The original stores are read, not changed.

## What is being isolated

The earlier temperature capability defect was in our OpenCode model configuration: the intended zero
was omitted on the wire, and Ollama substituted 1.0. The corrected capability is used for the
comparison. Successful launch, a valid individual tool call, and a finished coding task are separate
outcomes. The test must inspect actual tool events, files, verification results and Git history rather
than treating CLI exit zero as success.

These are direct OpenCode worker checks in disposable repositories. They do not exercise a cloud
planner, independent reviewer, Loom's merge gate, or MCP. Only one model is loaded at a time, using
existing local weights. There is no model download.

## Tool-definition serialization defect

Ollama's `_debug_render_only` response exposed a defect in the Qwen template used with Ollama 0.21.0.
The template renders `{{ .Function }}` directly, producing a Go struct representation such as
`{bash Execute ... {object <nil> <nil> [command] ...}}` where the model expects JSON. The HTTP request
from OpenCode itself contains the correct function schema and name.

The comparison runner repairs this only in its private model profile by replacing the expression
with `{{ json .Function }}`. The rendered prompt then contains valid JSON with `"name":"bash"`,
`"description"` and `"parameters"` fields. Original models and global configuration remain unchanged.
An explicit call-format hint alone did not overcome the malformed schema.

Before-fix rendered prompt: `/tmp/loom-small-_t8iysmb/rendered-prompt.json`.
After-fix rendered prompt: `/tmp/loom-small-t0otlq_6/rendered-prompt.json`.
This defect explains a malformed model input; it does not establish that every remaining failure
comes from the template or that fixing it guarantees reliable tool calling.

## Results

Neither selected Qwen passed the coding check. Neither edited or committed a file. The conditional
return to Phi was not triggered because Qwen did not provide a passing baseline. The earlier Phi
result remains: a real small file-read round trip passed, but coding failed.

| Check | Result | Seconds | Cgroup memory peak | Evidence under `/tmp/` |
| --- | --- | ---: | ---: | --- |
| 0.5B read, installed template | No native call; invented `read_counter.txt` tool | 19.90 | 1.52 GiB | `loom-small-00qw0rlf` |
| 1.5B read, installed template | No native call; invented `cat` tool | 33.31 | 2.34 GiB | `loom-small-l6z_wuok` |
| 1.5B read, explicit Bash-only instruction | No native call; invented `Execute` tool | 32.88 | 2.42 GiB | `loom-small-cpc0lfu8` |
| 1.5B read, explicit native format example | No native call | 36.03 | 2.32 GiB | `loom-small-_t8iysmb` |
| 1.5B read, JSON definition repair | Returned a Bash code block; no call | 34.63 | 2.34 GiB | `loom-small-t0otlq_6` |
| 0.5B coding, JSON definition repair | Returned unwrapped JSON; no call | 19.74 | 1.47 GiB | `loom-small-y7q43gox` |
| 1.5B coding, JSON definition repair | Returned fenced JSON; no call | 37.92 | 2.32 GiB | `loom-small-2fe8xxr6` |
| 0.5B read, bare-JSON parser | Returned fenced JSON; no call | 18.27 | 1.48 GiB | `loom-small-gupnqtd9` |
| 0.5B read, fenced-JSON parser | Returned bare JSON; no call | 17.94 | 1.42 GiB | `loom-small-aomawmgi` |
| 1.5B read, bare-JSON parser | Returned fenced JSON; no call | 37.00 | 2.33 GiB | `loom-small-6b7ih6jn` |

The alternate parser profiles are opt-in diagnostics, not production recommendations. Changing
the template also changes the model's prompt; these runs do not claim that the same generated text
was replayed through different parsers. They demonstrate inconsistent compliance with the selected
tool format. Native OpenCode execution and permission checks were never replaced with a text-to-shell
executor.

There were semantic errors as well as formatting errors. The 0.5B coding response tried to stage and
commit a changelog before creating it. The 1.5B response proposed writing `0` to the counter, rather
than the requested `1`. No such command executed because those responses were ordinary text at the
Ollama/OpenAI boundary. The captures show OpenCode receiving that text; it did not corrupt valid tool
calls into these outputs.

All ten runs exited before their deadline, with normal model stop reasons. Inputs used 464–532
tokens and outputs 9–54 tokens. None hit the 4096-token context or 512-token output limit. All cgroup
memory-pressure, OOM and OOM-kill counters were zero. The maximum measured peaks across the attempts
were 1.52 GiB for 0.5B and 2.42 GiB for 1.5B. These are cgroup measurements including the test processes,
not a promise of the same total memory use on another host.

## Reproduce and interpret

The user raised the memory ceiling to 16 GiB during this investigation. The
[runner](../../scripts/run_small_model_acceptance.py) applies that ceiling to the whole invocation,
with no swap, one pinned CPU, low scheduling priority, CPU-only inference, one loaded model and one
inference slot. Shared model settings are 4096 context tokens, 512 output tokens, temperature zero,
one model thread, batch size 64, flash attention and Q8 KV cache.

```sh
python3 scripts/run_small_model_acceptance.py --model qwen2.5-coder:0.5b --task coding --tool-format-hint --timeout 90
python3 scripts/run_small_model_acceptance.py --model qwen2.5-coder:1.5b --task coding --tool-format-hint --timeout 90
```

`--task read` checks a native `cat counter.txt` returning zero and the model reporting that value.
`--task coding` checks exact committed counter/changelog contents, unchanged branch, clean worktree,
an independently passing fixture test and an observed successful `sh verify.sh` call. Native Bash
completion must include exit code zero. The checker conservatively requires the verification command
as its own call; a compound invocation would need separate inspection. `--bare-tool-calls` and
`--fenced-tool-calls` select alternate Qwen history/parser formats in the private profile. They are
mutually exclusive and cannot be used with Phi, which uses the existing JSON-array template.

The first request also records Ollama's rendered prompt using `_debug_render_only`, without an extra
generation. Each workspace retains `result.json`, `create-profile.json`, `effective-profile.json`,
`rendered-prompt.json`, `request-N.json`, `response-N.body`, `opencode.log`, `ollama.log` and the repository.
The full HTTP response body is captured without changing model output.

Seven offline acceptance assertions passed: valid read/coding fixtures pass; wrong branches,
nonzero Bash exits and failed worker verification are rejected. Evidence:
`/tmp/loom-acceptance-review-kleximwd`. No Erlang application behavior changed in this comparison.

Final cleanup verification found no remaining test processes. All ten scratch repositories were
clean and still at their initial commits. Antigravity settings matched the original backup; the
comparison used private model profiles and did not change the shared model configuration.
