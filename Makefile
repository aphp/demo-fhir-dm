# Quick shortcuts for run_all_pipeline.sh
# Usage:
#   make            # full run
#   make infra-raw  # infra + raw only
#   make skip-omop  # full run but skip OMOP
#   make minio2hapi # re-push MinIO→HAPI and verify counts
#   make reset      # reset stack then full run

BASH="C:/Program Files/Git/bin/bash.exe"
SCRIPT=./run_all_pipeline.sh

# If Git Bash is in PATH, use it
ifeq ($(shell where bash 2>NUL | findstr /I "Git\\bin\\bash.exe"),)
# fallback to hard-coded path above
else
BASH=bash
endif

.PHONY: all infra-raw skip-omop minio2hapi reset hapi-gate

all:
	"$(BASH)" -lc '$(SCRIPT)'

infra-raw:
	"$(BASH)" -lc '$(SCRIPT) --only infra,raw'

skip-omop:
	"$(BASH)" -lc '$(SCRIPT) --skip omop'

minio2hapi:
	"$(BASH)" -lc '$(SCRIPT) --only minio-to-hapi,hapi-gate'

hapi-gate:
	"$(BASH)" -lc '$(SCRIPT) --only hapi-gate'

reset:
	"$(BASH)" -lc '$(SCRIPT) --reset'
