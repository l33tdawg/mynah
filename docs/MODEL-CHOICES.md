# Which model Mynah picks, and why

## Chat and live calls

Setup prefers Qwen 3.5 4B for local messages and voice notes. With at least 16 GB,
you can also try Qwen for local calls in the Mac app. For calls from a
phone, choose a cloud main model or enable Persona Voice on a Mac with
at least 32 GB of memory. Voice recognition and playback run on the Mac
in both cases. Persona is a separate 18.7 GB download under Settings →
Models. It can handle just the call or become the main model as well.
A cloud main model can still receive follow-up tasks after a local call.

See the [setup guide](../README.md#get-started) for the current choices.

## Cloud provider defaults

The following notes describe the fast and more capable cloud options.
They are historical measurements, not a list of installed local models.
Check `Sources/SageVoiceCore/Brain/CloudBrainModelCatalog.swift` for the
current provider identifiers.

This file is the reasoning behind those picks. Model names age out within
months — three of ours already have, see *Stale names found* below — so the
reasoning is written down here rather than left as a string constant with no
explanation next to it.

## Why the owner does not pick out of a catalogue

A model name is not a choice a person can make well. It is a lookup against a
catalogue that changes without notice, in a vocabulary the owner has no reason
to have learned, where a wrong answer does not fail loudly — it fails as an
appliance that takes a question and never answers. The owner who types a model
name a year from now is not making a mistake anybody could have warned them
about at the moment they made it.

What the owner does know, and can be asked, is who they hold an account with.
That is the whole of what setup asks.

## Why they still get a choice of two

For a while this file said the owner picked nothing at all, and the settings
screen offered no button. That went one step too far. It reasoned from *"they
cannot rank nine ids by benchmark"* — true — to *"they cannot want a slower,
better answer"*, which does not follow. Quick or careful is a judgement about
the question in front of them, and they are the only one who can make it.

So each provider offers exactly two: **Quick**, the default, and **Careful**.
The same two everywhere, in the owner's words rather than the vendor's — "flash",
"turbo", "instant" and "sol" all mean the same thing to four different companies
and nothing at all to the person choosing.

Two, not three. `gpt-5.6-terra` sits between OpenAI's pair at $2/$12 and is left
out on purpose: a middle option is the one the owner has no basis to choose.

**The pair is enforced by the type.** `CloudBrainModelCatalog.Pick` has no
single-model initialiser, so a provider cannot be added with one tier and
quietly offer half of what every other provider offers. The previous table held
one id per provider and grew a second tier nowhere — a table that merely *ought*
to stay uniform is the same class of promise as the comment that started this
file.

## What gets offered

**Offer what we have measured. Omit what we have not.**

Not a flat catalogue of everything that could work, and not a curation based on
*"providers a non-technical owner has plausibly heard of"* — that earlier rule
encoded an assumption about who the owner is, produced a US-shaped list, and was
self-fulfilling, because you cannot choose a provider you are never shown.

The replacement curates on evidence we can gather rather than on taste. A voice
appliance whose picker offers a brain it then refuses to call through is the
picker and the caller disagreeing about what the product is.

## What "the right model" means here

This is an appliance you talk to. In that order:

1. **It has to hold a conversation at conversational speed.** A reply that
   arrives after twenty seconds is not a reply, it is a timeout with text
   attached. This rules out the top of every vendor's range regardless of how
   much better it reasons.
2. **It has to route tools correctly.** Mynah's answers come from SAGE — its
   memory, its tasks, its agents. A model that talks fluently and never calls a
   tool is worse than one that refuses, because it will confidently answer from
   nothing. This is the property that fails silently and therefore the one worth
   testing.
3. **Then, and only then, cheapest.** The owner pays per token for a device that
   sits there all day. Cost is a real constraint, but it is the tiebreak.

(1) and (3) point the same way; (2) does not. Cheap fast models are exactly
where tool routing gets unreliable, so (2) has to be checked rather than assumed.

## What "measured" has to mean

**Not a vibe and not a vendor claim.** Time to first token and time to a
complete short answer, on the owner's machine, against the same prompt — the
thing that decides whether a call works.

This is worth stating plainly because vendor speed figures are seductive and
several appear in the notes below. Groq publishes 560 tokens/sec for
`llama-3.1-8b-instant`. That number is a reason to *go and measure*; it is not a
measurement, and it is not what this table records.

## The picks

| Provider | Quick (default) | Careful | Reads pictures | Offered in setup | Grounded |
|---|---|---|---|---|
| Anthropic | `claude-haiku-4-5` | `claude-sonnet-5` | both | **yes** — in use and known | 2026-09-13 |
| OpenAI | `gpt-5.6-luna` | `gpt-6-astra` | both | **yes** — in use and known | 2026-09-13 |
| DeepSeek | `deepseek-flash` | `deepseek-v4-pro` | **Quick only** | **yes** — owner's own evidence | 2026-09-13 |
| Groq | `llama-3.1-8b-instant` | `llama-3.3-70b-versatile` | neither | no — unmeasured | 2026-09-13 |
| Kimi (Moonshot) | `kimi-k2.6` | `kimi-k3` | both | no — unmeasured | 2026-09-13 |
| Gemini (Google) | `gemini-3.8-flash` | `gemini-2.5-pro` | both | no — legacy resolution only | 2026-09-13 |
| GLM (Zhipu) | *not confirmed on our endpoint* | — | — | no | 2026-07-29 |

**Grounded** means both ids were read off the vendor's own current documentation
on the date shown, not recalled. **Offered** is a separate question and a higher
bar: naming a model is not measuring it.

The sweep on **2026-09-13** re-read every provider's catalogue rather than
trusting the 2026-08-01 rows, and moved three picks: OpenAI's pro end, DeepSeek's
whole row (see below), and Gemini's quick end. It also added a **Reads pictures**
column, because a model name is not the only thing that decides what an owner can
send.

### Anthropic — `claude-haiku-4-5` / `claude-sonnet-5`

$1/$5 per million tokens against $3/$15, both with full tool use. 200K context,
far more than a spoken conversation reaches. The quick one is the cheapest thing
in the range that meets (1) and (2), which is the rule applied exactly.

### OpenAI — `gpt-5.6-luna` / `gpt-6-astra`

$0.20/$1.20 against $10/$50 — the cost-optimised and frontier ends of the range,
both with function calling and both listing `Input modalities: text, image`.
`gpt-5.6-terra` at $2/$12 is the middle option left out for the reason given
above.

**The pro end moved from `gpt-5.6-sol` ($5/$30) to `gpt-6-astra` on
2026-09-13.** Not because sol had gone away — it has not, and it stays in the
vision table so an owner stored on it keeps its eyes — but because the Careful
row exists to offer the best answer available, and Astra is described by its own
model page as the most capable the vendor has. An owner reaching for Careful
should not have to know that a model shipped since the last sweep.

*(An earlier revision of this file put luna at $1/$6 and terra at $2.50/$15,
recalled rather than read. Corrected against the vendor's page on 2026-08-01 —
which is the whole argument for the "Grounded" column existing.)*

### DeepSeek — `deepseek-flash` / `deepseek-v4-pro`, and a difference that matters

$0.15/$0.60 per million at peak against $1.32/$3.96 — an order of magnitude
below everything else here at the quick end. 1M context, 384K output. Offered on
the owner's direct evidence: he uses it and reports it fast. That counts, and it
is better evidence than a spec sheet.

**Renamed on 2026-09-13, and the rename is not cosmetic.** DeepSeek's Models &
Pricing page now lists exactly two models — `deepseek-flash` (DeepSeek-V4.1-Flash)
and `deepseek-v4-pro` (DeepSeek-V4-Pro-0813) — and one feature row separates
them for this product:

| | `deepseek-flash` | `deepseek-v4-pro` |
|---|---|---|
| Vision | **✓** | Not supported |

So **DeepSeek is the one provider here where Careful cannot see a picture.** That
is the vendor's split. Nothing in this app can fix it, and the honest thing is to
say it on the model picker rather than let an owner discover it by sending a
photo of something they wanted read: the Careful row carries "Can't read
pictures — Quick can."

The names `deepseek-v4-flash` and `deepseek-v4-flash-vision-exp` this file used
to list are retired but still accepted, and DeepSeek serves both from the current
Flash model. They stay in `CloudBrainModelCatalog.visionModels` for exactly that
reason: every owner who set their brain up before this release is stored on one
of them, and a name refresh that took their vision away would be the worst
possible way to ship this feature.

The legacy aliases `deepseek-chat` and `deepseek-reasoner` were **discontinued
on 2026-07-24**. Neither may come back; a test asserts it.

### Gemini — `gemini-3.8-flash` / `gemini-2.5-pro`, and why that still looks wrong

**The pro row is older than the quick row, on purpose.** The naming convention
every other provider here follows does not hold for Google: the 3.x family ships
Flash models, and the newest Pro — Gemini 3.1 Pro — is still marked a **preview**.
A preview id has no business in a shipped
appliance — previews get withdrawn without a deprecation window — so the careful
tier is the current stable `gemini-2.5-pro`, deliberately an older family than
its own quick tier.

The quick row moved to `gemini-3.8-flash` on 2026-09-13: Google's models page
describes 3.8 as "our most intelligent Flash model" and marks it **Stable**, with
3.7 and 3.6 listed as previous-generation. Nothing was broken on 3.6; the pick
was two releases behind.

This is the pick most likely to be "tidied up" by someone who notices the
mismatch. Doing so produces a 404 on the owner's key. Recorded here and asserted
in `CloudBrainModelCatalogTests` for that reason.

### Kimi (Moonshot) — `kimi-k2.6` / `kimi-k3`

`kimi-k3` is the flagship at $3/$15 with a 1M context and documented tool calls.
The quick tier is **not** the faster-sounding `kimi-k2.7-code-highspeed`: that is
a coding specialist, and this is something you hold a conversation with — the
right speed and the wrong shape. `kimi-k2.6` is the general-purpose model.

This replaces `kimi-k2-0905-preview`, which Moonshot had already deprecated and
which this repo was still carrying.

## What reads a picture

A model id says nothing about whether it can look at the photograph the owner
sends, and the two are decided together in practice: a provider whose Quick row
cannot see is not the provider to send a ticket photo to.

**Hosted.** `CloudBrainModelCatalog.visionModels` is the table, one entry per
provider, and it was read off the vendors' pages on 2026-09-13. A model missing
from it reads as **blind** — the pessimistic direction on purpose, because
putting an image block on the wire for a model that cannot parse one turns a
photo into a failed turn, and a model that silently ignores it turns a photo
into a confident wrong answer about something it never saw.

**Local.** The appliance's own brain, `qwen3.5:4b`, is **multimodal** — the
family's page calls it "a family of open-source multimodal models" and every one
of its 64 tags lists `Text, Image input`. So the default fully-local setup reads
pictures with no second model, no extra memory, and nothing leaving the Mac.
`LocalBrainModelCatalog.seesImages(model:)` carries the family list
(`qwen3.5`, `qwen3.8`, the `-vl` Qwens, `gemma3`/`gemma4`, `llava`,
`minicpm-v`, `moondream`) and everything else local reads as blind, which is what
stopped a text-only local model being told it could see.

### `qwen3.8-flash-next` — checked, rejected, written down

It reads as the obvious upgrade: "flash", newer, multimodal. **It is not a small
model.** Its six published tags are all 125B mixture-of-experts builds between
105 GB and 360 GB. "Flash" is a claim about tokens per second, not about size,
and nothing of that shape runs beside a brain on a 16 GB Mac.

Recorded here because the name invites exactly the same afternoon twice.

### The small describer, and why it is not in this release

The plan for a local brain that cannot see was a second, tiny local model to
describe the picture for it: `qwen3.5:0.8b` at 1.0 GB, the smallest tag of the
family whose vision encoder the appliance already installs. It is a real idea
and it stays written down here rather than half-built.

What stopped it is that **the default local brain does not need it.** Mynah
installs `qwen3.5:4b` and sets it up itself, and that model sees. A describer
would be a gigabyte of weights downloaded for every owner, to cover a
configuration — a text-only local model pulled by hand — that Mynah does not
create. Pulling it lazily has no good moment either: the only trigger is a
picture arriving mid-turn, and a 1 GB download inside a voice turn is worse than
the honest sentence it would replace.

So a local owner on a text-only model is told the picture was kept and not
looked at, which is true, and switching to the local brain Mynah installs — or
to any hosted model with a check in the Reads pictures column — is one move away.

### Groq — `llama-3.1-8b-instant`, named but not offered

Groq's whole proposition is speed and the published figure is 560 tokens/sec,
with tool use explicitly supported. It would be easy to wave this through on
that basis. It stays out because a vendor's tokens/sec is not the measurement
this table requires, and expecting is what this project has repeatedly been
wrong about. **This is the row most likely to move**, and moving it is one
measurement's work, not an implementation's.

### Kimi and GLM — not settled

**Kimi:** settled on 2026-08-01, see above. Named, still not measured, still not
offered in setup.

**GLM — and it is now costing something.** GLM used to be *offered in setup*
with this row blank, which meant an owner could read the instructions, open the
Zhipu console, put credit on a card, paste a working key, and be refused —
because `BrainFactory.defaultModelName` fell through to its `?? "local-model"`
and asked Zhipu for a model by that name. The planner now refuses to offer a
provider it has no pick for, so GLM is absent from the menu until this row is
filled.

**That is an unfinished job, not a decision.** It is not the US-bias problem the
offer list was rewritten to fix: that was about hiding providers that *worked*.
Bringing GLM back needs exactly one thing — a `glm-*` id verified against
`open.bigmodel.cn/api/paas/v4`, ideally two so it can carry a Quick and a
Careful tier like everything else. `glm-5` is confirmed on that endpoint with
function calling (2026-08-01) but is documented as reachable through the GLM
Coding Plan rather than plain pay-per-token, and no cheap tier has been
confirmed there at all. The vendor's pricing page renders in JavaScript and
returns nothing to fetch, so this wants an account and five minutes rather than
more reading.

Previously recorded here, still true and still not enough:
`GLM-5-Turbo` exists and is described as optimised for agent workflows
and tool use, at roughly $1.20/$4. But our backend talks to
`open.bigmodel.cn/api/paas/v4`, and the id confirmed above was on a third-party
router with its own namespace. **An id that is correct somewhere else is not a
grounded id here**, so the row stays blank.

A blank row is not an unfinished doc. It is the reason that provider is absent
from the picker, and it should be read that way.

## Stale names found while doing this

Three model names already in the codebase have expired. Recording them because
they are the argument for this file existing:

| Name in repo | Status | Now |
|---|---|---|
| `kimi-k2-0905-preview` | **deprecated** by Moonshot | replaced by `kimi-k2.6` |
| `gpt-5` | superseded by the `gpt-5.6-*` family | gone |
| `llama-3.3-70b-versatile` | serves tools at 280 tok/s — half `llama-3.1-8b-instant` | kept, as Groq's *careful* tier |
| `deepseek-chat`, `deepseek-reasoner` | **discontinued 2026-07-24** | gone |

None of these caused a visible failure, because none is on a path an owner
reaches today. That is exactly how the next one will arrive too.

`llama-3.3-70b-versatile` is worth noting as the one that moved rather than
died: half the speed was disqualifying when there was one pick per provider and
that pick had to be fast. With two tiers it is exactly what the careful tier is
for. A stale name and a name in the wrong slot are different problems.

## What catches it when a name here goes stale

Two mechanisms, both running against the owner's own key rather than against a
measurement somebody took once:

- **`BrainKeyValidator` (`Setup/APIKeyOnboarding.swift`)** sends one real request
  carrying one real tool and checks the model actually called it. If it replies
  but ignores the tool, the verdict is `.unusable` and the owner is told so in
  the sheet, at the moment they paste the key — not hours later as silence.
  That is criterion (2), tested per owner, per provider, against the provider's
  catalogue as it is that day.

- **`BrainAvailability` via `OpenAICompatBackend.availability()`** lists
  `/v1/models` and reports `modelNotOffered(model:offered:)` when our pick is not
  in the account's catalogue — carrying what *was* offered, which is what turns
  the failure into something the next maintainer can act on.

When a vendor retires a name in this table, `Verdict.modelGone` fires at
selection time and says so plainly: *the key is fine, this build's model is
gone, this needs a Mynah update rather than anything from you.* No retry button,
because there is nothing for the owner to retry.

That check used to exist and return a bare `Bool`, so a retired model was
indistinguishable from a bad key, an expired card, and dropped Wi-Fi. That is
the failure this table is the first line of defence against and the validator is
the second.

## When you change a pick

Change the reasoning too. If a row says a model was chosen for speed and tool
routing and you swap it, the next person needs to know whether the old one was
withdrawn, was too slow, or stopped calling tools — three different next moves.

And if you cannot verify an id against **the endpoint we actually call**, leave
the row blank and say so. That is what the blanks above are.
