SHELL := /bin/sh

.DEFAULT_GOAL := check
.PHONY: check

check:
	@sh Scripts/check-dependency-policy.test.sh
	@sh Scripts/check-dependency-policy.sh
	@swift package dump-package >/dev/null
	@git diff --check
	@! git grep -nI -E '[[:blank:]]+$$'
