#!/usr/bin/env bash
# Used only by the disposable amd64 runners. Image config ID reviewed from
# successful provider probe 52457556380, evidence artifact 18119468999.
cba_require_reviewed_disposable_image() {
 if [[ $# -ne 2 || ! "$1" =~ ^(public\.ecr\.aws/|docker\.io/|ghcr\.io/)?supabase/postgres:17\.12\.0\.012$ ||
       "$2" != sha256:407e2a430da86b95e9bd135dc2fab113265a6074d9c64b20e4f098829c98f626 ]]; then
  echo 'CB_A_DISPOSABLE_POSTGRES_IMAGE_REVIEW_REQUIRED' >&2
  return 1
 fi
}
