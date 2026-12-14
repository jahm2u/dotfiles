---
name: secrets
description: Where Jeff's machine-wide credentials live and how to use them without the value reaching the chat. Load before using the Cloudflare API, a Gemini or OpenAI API key, an OpenBao secret through hl-secret, creating an API token, or logging into a website in Jeff's browser with a password.
---

# Credentials (machine-wide): use, never look

Never print or commit a key or token. A value goes into a command's environment or a pipe, never
into the terminal or the chat.

**Logging into a site in Jeff's browser is allowed** (Jeff, 2026-12-13: "it can paste from openbao
it just cant let anything go to our chat logs"). The value travels by clipboard, never as a tool
argument, because tool arguments are written to the transcript:

```bash
H=/Users/v/repos/02_personal/homelab/hosts/ct236-openbao/hl-secret
$H fields homelab/web/<site>                                   # field names only
$H run homelab/web/<site> -- sh -c 'printf %s "$PASSWORD" | pbcopy'
# focus the field, send the paste keystroke (Meta+V), submit, then:
printf '' | pbcopy
```

Never pass a secret to `fill`, `type_text` or `evaluate_script`, never read the field back, and do
not screenshot a page that shows it. When Jeff says a password is already on his clipboard, paste
it the same way. 2FA codes and anything not in OpenBao stay with Jeff.

## Cloudflare API

Jeff's Cloudflare account ("Jeff@thesearchpro.com's Account", id `1a075ec3c5d2074572c9799fbb26d05c`) holds
ajudaduda.com, ilovejeff.co, babaflow.ai, coderady.com, hamercraft.com and other zones. API tokens
live in OpenBao, never in a file in a repo. Use them through the homelab vault helper, **use, never
look**: the value goes into the command's environment, never into a terminal or the chat.

```bash
H=/Users/v/repos/02_personal/homelab/hosts/ct236-openbao/hl-secret
$H fields homelab/cloudflare/ajudaduda-zone          # token, token_id, zone_id, account_id
$H run homelab/cloudflare/ajudaduda-zone -- bash -c 'curl -s -H "Authorization: Bearer $TOKEN" \
  "https://api.cloudflare.com/client/v4/zones/$ZONE_ID/managed_headers"'
```

| Vault path | Scope (made 2026-11-21) |
|---|---|
| `homelab/cloudflare/ajudaduda-zone` | zone **ajudaduda.com** only: Dynamic URL Redirects **write**, Managed headers read, Transform Rules read, Zone read; plus account-wide **Access: Apps and Policies write**. No DNS, no tunnel, no Workers |
| (on CT 205) `/root/.cloudflared/api-token` | `duda-tunnel`'s ingress only; it cannot see zones. See `homelab/network/tunnels.md` |

**When a task needs more than these:** don't widen the existing token. Make a new, narrow one. If
the chrome-devtools MCP is connected, open `https://dash.cloudflare.com/profile/api-tokens` in
Jeff's Chrome and let him log in (2FA); never type his password. From the logged-in page,
`evaluate_script` can call the dashboard's own API. List permission groups with
`GET /api/v4/user/tokens/permission_groups`, then create the token with `POST /api/v4/user/tokens`.
Have the page write the new value to the clipboard (`navigator.clipboard.writeText`) and return
only the token id, the length and a sha256 prefix. Then run
`pbpaste | $H set homelab/cloudflare/<name> token` and `printf '' | pbcopy`, and verify with
`/client/v4/user/tokens/verify` through `$H run`. Record the new path in this table and in
`homelab/ops/secrets-inventory.md`.

## Gemini API key

A Google Gemini API key lives at `~/.config/gemini/api_key` (mode 600; also honoured as
`$GEMINI_API_KEY`). Use it for anything Gemini-shaped: YouTube transcripts/summaries (Gemini
takes a YouTube URL directly as `file_data`, so no yt-dlp or captions needed), long-document or
video/audio understanding, or a second-opinion model. Helper, stdlib only:

```bash
~/.config/gemini/gemini.py yt-transcript "<youtube-url>" --out /tmp/yt/<id>.md   # verbatim, [mm:ss] stamps
~/.config/gemini/gemini.py yt-summary    "<youtube-url>"                          # key points
~/.config/gemini/gemini.py prompt        "<text>" [--model gemini-2.5-pro]        # default gemini-2.5-flash
```

REST endpoint if calling directly: `POST https://generativelanguage.googleapis.com/v1beta/models/<model>:generateContent`
with header `x-goog-api-key`. Never print or commit the key; write transcripts to a file and summarise, don't paste them whole.

Some machines have it as `~/.config/gemini/api-key` (hyphen, chmod 600) instead; Mini-2024 has
`api_key` (checked 2026-12-13). Use whichever exists. Source is the
moderation bot's dev key in SSM (`/ipmedia-approvalbot-dev/gemini-api-key`, profile `ipmedia-ai`,
us-east-2); if the file is missing, re-pull it from there without echoing it. To watch or
summarize a video (YouTube URL or local file) use the `gemini-video` skill
(`~/.claude/skills/gemini-video/scripts/gemini.py`); it is a good fit for a subagent when the
notes are long. Keep outputs outside project repos unless asked.

## OpenAI API key

An OpenAI API key lives at `~/.config/openai/api-key` (mode 600, one line; copied from mini-mp on
2026-10-18, and mini-mp has it at the same path). Use it for image generation and editing
(`gpt-image-1`), a second-opinion model, or anything else OpenAI-shaped. Codex doesn't need it,
because Codex logs in through ChatGPT. Read it as `$(tr -d '[:space:]' < ~/.config/openai/api-key)`,
and send it as `Authorization: Bearer`.

For mascot/widget art (consistent character poses as transparent cutouts, status-coloured previews) use
the `mascot-art` skill, which wraps both keys. For other images use the `openai-image` skill
(`~/.claude/skills/openai-image/scripts/gen_image.py`). Never print or commit either key. If the
file is missing, ask Jeff to copy the key and run
`! pbpaste > ~/.config/openai/api-key && chmod 600 ~/.config/openai/api-key`.
