---
rev: 226
id: "n_0771_e5fb"
type: "note"
title: "Review heuristic for flutter_agent PRs: when a diff adds a new argument at a shared call site (builtinTools(...) in agent_cli.dart, widget constructor threading in flutter_app settings/screens), verify no EXISTING argument was silently displaced — twice in one week this caused dead-in-production features (#67: publishService never threaded → poller dead; #70: shellJobs dropped → bash background jobs dead). CI misses both shapes: MemoryExecutionEnv doesn't support jobs, and widget wiring isn't exercised through real navigation paths. Ask for/inspect a wiring test through the real host path."
author: "agent"
date: "2026-09-08T13:31:15.725528Z"
area: "project"
topics: []
source: "agent"
accessCount: 0
importance: 0.5
level: 3
tags: ["#note", "#source_agent", "review-heuristic", "flutter_agent"]
---


# Note: n_0771_e5fb

Review heuristic for flutter_agent PRs: when a diff adds a new argument at a shared call site (builtinTools(...) in agent_cli.dart, widget constructor threading in flutter_app settings/screens), verify no EXISTING argument was silently displaced — twice in one week this caused dead-in-production features (#67: publishService never threaded → poller dead; #70: shellJobs dropped → bash background jobs dead). CI misses both shapes: MemoryExecutionEnv doesn't support jobs, and widget wiring isn't exercised through real navigation paths. Ask for/inspect a wiring test through the real host path.

**By:** [[agent]]
**Date:** 2026-09-08T13:31:15.725528Z
**Area:** [[project|project]]
