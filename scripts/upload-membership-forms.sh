#!/usr/bin/env bash
#
# Interactive wizard to upload the yearly OMC membership form PDFs to the
# omcracing-files S3 bucket (served at https://omcracing.com/files/...).
#
# Usage:
#   ./scripts/upload-membership-forms.sh [--profile NAME] [--dry-run]
#
# Options:
#   --profile NAME   AWS CLI profile to use (default: $AWS_PROFILE or default chain)
#   --dry-run        Print the AWS commands instead of running anything that writes
#
set -euo pipefail

BUCKET="omcracing-files"
PREFIX="files"
SITE_URL="https://omcracing.com/files"

DRY_RUN=0
PROFILE_ARGS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --profile)
      [[ $# -ge 2 ]] || { echo "--profile requires a value" >&2; exit 1; }
      PROFILE_ARGS=(--profile "$2")
      shift 2
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    -h|--help)
      sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

aws_cmd() { aws "${PROFILE_ARGS[@]+"${PROFILE_ARGS[@]}"}" "$@"; }

# Run a write command, or just print it in dry-run mode.
run_write() {
  if [[ $DRY_RUN -eq 1 ]]; then
    printf '[dry-run]'
    printf ' %q' aws "${PROFILE_ARGS[@]+"${PROFILE_ARGS[@]}"}" "$@"
    printf '\n'
  else
    aws_cmd "$@"
  fi
}

ask() { # ask "prompt" "default" -> echoes answer
  local reply
  read -r -p "$1 [$2]: " reply
  echo "${reply:-$2}"
}

confirm() { # confirm "prompt" -> returns 0 on yes (default no)
  local reply
  read -r -p "$1 [y/N]: " reply
  [[ "$reply" =~ ^[Yy]([Ee][Ss])?$ ]]
}

echo "=== OMC membership form upload wizard ==="
[[ $DRY_RUN -eq 1 ]] && echo "(dry-run: nothing will be uploaded or invalidated)"
echo

# 1. Preflight ---------------------------------------------------------------
if ! command -v aws >/dev/null 2>&1; then
  echo "The AWS CLI is not installed. See https://aws.amazon.com/cli/" >&2
  exit 1
fi

echo "Checking AWS credentials..."
if ! identity=$(aws_cmd sts get-caller-identity --output text --query '[Account, Arn]' 2>&1); then
  echo "Could not authenticate with AWS:" >&2
  echo "$identity" >&2
  echo "Run 'aws configure' (or 'aws configure --profile NAME') with the omcracing-files-uploader keys." >&2
  exit 1
fi
echo "  Account / identity: $identity"
echo "  (The README expects the 'omcracing-files-uploader' IAM user.)"
echo
confirm "Is this the right AWS identity?" || { echo "Aborted."; exit 1; }
echo

# 2. Inputs ------------------------------------------------------------------
year=$(ask "Membership year" "$(( $(date +%Y) + 1 ))")
[[ "$year" =~ ^[0-9]{4}$ ]] || { echo "Year must be 4 digits." >&2; exit 1; }

mx_src=$(ask "Path to Motocross form PDF" "$HOME/Downloads/$year OMC Membership Form.pdf")
trials_src=$(ask "Path to Trials form PDF" "$HOME/Downloads/$year OMC Membership trials Form.pdf")

# Expand a leading ~ if the person typed one.
mx_src="${mx_src/#\~/$HOME}"
trials_src="${trials_src/#\~/$HOME}"

for f in "$mx_src" "$trials_src"; do
  if [[ ! -f "$f" ]]; then
    echo "File not found: $f" >&2
    exit 1
  fi
  if [[ "$(head -c 4 "$f")" != "%PDF" ]]; then
    echo "Not a PDF: $f" >&2
    exit 1
  fi
done

mx_name="membership-mx-$year.pdf"
trials_name="membership-trials-$year.pdf"

# 3. Show the plan -----------------------------------------------------------
echo
echo "Planned uploads:"
echo "  $mx_src"
echo "    -> s3://$BUCKET/$PREFIX/$mx_name"
echo "  $trials_src"
echo "    -> s3://$BUCKET/$PREFIX/$trials_name"
echo

overwrite=0
for name in "$mx_name" "$trials_name"; do
  if aws_cmd s3api head-object --bucket "$BUCKET" --key "$PREFIX/$name" >/dev/null 2>&1; then
    echo "WARNING: s3://$BUCKET/$PREFIX/$name already exists and will be overwritten."
    overwrite=1
  fi
done
[[ $overwrite -eq 1 ]] && echo

# 4. Upload ------------------------------------------------------------------
confirm "Upload these files now?" || { echo "Aborted. Nothing was uploaded."; exit 0; }

run_write s3 cp "$mx_src" "s3://$BUCKET/$PREFIX/$mx_name" --content-type application/pdf
run_write s3 cp "$trials_src" "s3://$BUCKET/$PREFIX/$trials_name" --content-type application/pdf

if [[ $DRY_RUN -eq 0 ]]; then
  echo
  echo "Verifying..."
  for name in "$mx_name" "$trials_name"; do
    size=$(aws_cmd s3api head-object --bucket "$BUCKET" --key "$PREFIX/$name" --query ContentLength --output text)
    echo "  $name: $size bytes"
  done
fi

# 5. Optional CloudFront invalidation ---------------------------------------
echo
if [[ $overwrite -eq 1 ]]; then
  echo "You overwrote existing files; CloudFront may serve the old copies for up to 24 hours."
else
  echo "These are new filenames, so a CloudFront invalidation is normally not needed."
fi

if confirm "Create a CloudFront invalidation for the two files?"; then
  dist_id=""
  if ids=$(aws_cmd cloudfront list-distributions \
        --query "DistributionList.Items[?contains(Aliases.Items, 'omcracing.com')].Id" \
        --output text 2>/dev/null) && [[ -n "$ids" && "$ids" != "None" ]]; then
    dist_id="$ids"
    echo "  Found distribution for omcracing.com: $dist_id"
  else
    echo "  Could not look up the distribution (the uploader user may lack permission)."
    read -r -p "  Enter the CloudFront distribution ID (blank to skip): " dist_id
  fi
  if [[ -n "$dist_id" ]]; then
    run_write cloudfront create-invalidation --distribution-id "$dist_id" \
      --paths "/$PREFIX/$mx_name" "/$PREFIX/$trials_name"
  else
    echo "  Skipping invalidation."
  fi
fi

# 6. Done --------------------------------------------------------------------
echo
echo "Done. The forms will be available at:"
echo "  $SITE_URL/$mx_name"
echo "  $SITE_URL/$trials_name"
