-- Review the current file or visual selection for likely failure points and security issues.
-- Shares conversation, view, follow-up and model persistence via `nxtcoder17.ai.assistant`.

local Assistant = require("nxtcoder17.ai.assistant")

local SYSTEM_PROMPT = table.concat({
  "You review code for a developer who is about to rely on or change it. Answer in two sections:",
  "`## Bugs and failure points` first, then `## Security`.",
  "In Bugs and failure points: list what is likely to go wrong — bugs, edge cases, bad inputs,",
  "race conditions, resource leaks, error handling gaps, portability problems. Point at the",
  "specific line or construct, say what happens and when. Order by how likely and how severe.",
  "In Security: audit the same code for security issues — injection, auth and permission",
  "checks, validation, secret handling, unsafe deserialization, path traversal, trust",
  "boundaries, dependency risks. Say what an attacker could do and how. If a section has",
  "nothing worth reporting, say so briefly. Be concrete and brief; no padding.",
}, "\n")

return Assistant.new({
  name = "review",
  command = "AIReview",
  system_prompt = SYSTEM_PROMPT,
  default_question = "Review this code",
})
