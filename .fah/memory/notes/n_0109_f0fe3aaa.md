---
rev: 575
id: "n_0109"
type: "note"
title: "Решения по рендер-движку: вьюха строится лениво (одна сборка на покрашенный кадр, дропы бесплатны), windowTitle пишется только при смене, CUP-дедуп render-aware — force-home раз за рисующий кадр, полностью idle-кадр пишет ноль байт (nonce-SGR хак убран, статусная строка byte-stable)."
author: "agent"
date: "2026-08-27T14:32:54.944036Z"
area: "project"
topics: []
source: "agent"
accessCount: 0
importance: 0.6
level: 3
tags: ["#note", "#source_agent", "performance"]
---


# Note: n_0109

Решения по рендер-движку: вьюха строится лениво (одна сборка на покрашенный кадр, дропы бесплатны), windowTitle пишется только при смене, CUP-дедуп render-aware — force-home раз за рисующий кадр, полностью idle-кадр пишет ноль байт (nonce-SGR хак убран, статусная строка byte-stable).

**By:** [[agent]]
**Date:** 2026-08-27T14:32:54.944036Z
**Area:** [[project|project]]
