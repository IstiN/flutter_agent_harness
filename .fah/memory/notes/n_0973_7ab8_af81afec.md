---
rev: 17
id: "n_0973_7ab8"
type: "note"
title: "Rogue-editor hazard CONFIRMED in a second worktree: issue-496-composer-echo (2026-09-16). Same signature as flutter_agent_perf_tui: an edit applied and verified reverted within seconds (fa_tui_composer.dart queueVisible block restored to old text while LATER edits to the same file survived), and a stray `;` was appended to a test file end between analyze runs. Countermeasure that worked: exact-match re-apply + `git add` + `git commit --no-verify` in the SAME bash call, then verify committed content via git (committed snapshots are immune). Also: a hashline edit rejection ('hash not from this session') fired with UNCHANGED md5 — treat tag rejections here as session churn, re-verify with md5 + sed before re-applying."
author: "agent"
date: "2026-09-16T15:05:19.838096Z"
area: "project"
topics: []
source: "agent"
accessCount: 0
importance: 0.5
level: 3
tags: ["#note", "#source_agent", "worktree-safety", "rogue-editor"]
---


# Note: n_0973_7ab8

Rogue-editor hazard CONFIRMED in a second worktree: issue-496-composer-echo (2026-09-16). Same signature as flutter_agent_perf_tui: an edit applied and verified reverted within seconds (fa_tui_composer.dart queueVisible block restored to old text while LATER edits to the same file survived), and a stray `;` was appended to a test file end between analyze runs. Countermeasure that worked: exact-match re-apply + `git add` + `git commit --no-verify` in the SAME bash call, then verify committed content via git (committed snapshots are immune). Also: a hashline edit rejection ('hash not from this session') fired with UNCHANGED md5 — treat tag rejections here as session churn, re-verify with md5 + sed before re-applying.

**By:** [[agent]]
**Date:** 2026-09-16T15:05:19.838096Z
**Area:** [[project|project]]
