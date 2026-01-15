#!/bin/bash

# PR Scrapper - Filters PRs excluding those with base commits in CSV and after cutoff date
# Also filters out "easy" PRs (docs only, few files, no tests, etc.)
# Usage: ./scrapper.sh <github_repo_url> <cutoff_date> <csv_file>
# Example: ./scrapper.sh https://github.com/symengine/symengine 12/31/2019 ./commits.csv

set -e

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m' # No Color

# =============================================================================
# CONFIGURATION - Adjust these thresholds to tune "easy" PR filtering
# =============================================================================
MIN_FILES_CHANGED=3          # Minimum number of files changed
MIN_ADDITIONS=20             # Minimum lines added
REQUIRE_TESTS=true           # Require at least one test file to be modified
SKIP_DOCS_ONLY=true          # Skip PRs that only modify documentation files

# Labels that indicate "easy" or trivial PRs (case-insensitive matching)
EASY_LABELS="documentation|docs|typo|readme|spelling|chore|trivial|minor|formatting|style|cosmetic"

# File patterns considered as documentation (not real code changes)
DOC_PATTERNS="\.md$|\.rst$|\.txt$|LICENSE|CHANGELOG|CONTRIBUTING|AUTHORS|\.github/|docs/"

# File patterns that indicate test files
TEST_PATTERNS="test|spec|_test\.|\.test\.|tests/|spec/|__tests__"

# Check arguments
if [ $# -ne 3 ]; then
    echo -e "${RED}Error: Invalid number of arguments${NC}"
    echo "Usage: $0 <github_repo_url> <cutoff_date> <csv_file>"
    echo "Example: $0 https://github.com/symengine/symengine 12/31/2019 ./commits.csv"
    exit 1
fi

REPO_URL="$1"
CUTOFF_DATE="$2"
CSV_FILE="$3"

# Validate GitHub URL and extract owner/repo
if [[ ! "$REPO_URL" =~ ^https://github\.com/([^/]+)/([^/]+)/?$ ]]; then
    echo -e "${RED}Error: Invalid GitHub repository URL${NC}"
    echo "Expected format: https://github.com/owner/repo"
    exit 1
fi

OWNER="${BASH_REMATCH[1]}"
REPO="${BASH_REMATCH[2]}"

# Output file for results
OUTPUT_FILE="${REPO}_fine_commits.txt"

# Check if CSV file exists
if [ ! -f "$CSV_FILE" ]; then
    echo -e "${RED}Error: CSV file not found: $CSV_FILE${NC}"
    exit 1
fi

# Check if gh CLI is installed
if ! command -v gh &> /dev/null; then
    echo -e "${RED}Error: GitHub CLI (gh) is not installed${NC}"
    echo "Install it from: https://cli.github.com/"
    exit 1
fi

# Check if authenticated with gh
if ! gh auth status &> /dev/null; then
    echo -e "${RED}Error: Not authenticated with GitHub CLI${NC}"
    echo "Run: gh auth login"
    exit 1
fi

# Convert cutoff date to epoch for comparison
# Handle date format MM/DD/YYYY
if [[ "$CUTOFF_DATE" =~ ^([0-9]{1,2})/([0-9]{1,2})/([0-9]{4})$ ]]; then
    MONTH="${BASH_REMATCH[1]}"
    DAY="${BASH_REMATCH[2]}"
    YEAR="${BASH_REMATCH[3]}"
    CUTOFF_EPOCH=$(date -d "$YEAR-$MONTH-$DAY 23:59:59" +%s 2>/dev/null) || {
        echo -e "${RED}Error: Invalid date format${NC}"
        exit 1
    }
else
    echo -e "${RED}Error: Invalid date format. Use MM/DD/YYYY${NC}"
    exit 1
fi

echo -e "${GREEN}PR Scrapper${NC}"
echo "Repository: $OWNER/$REPO"
echo "Cutoff Date: $CUTOFF_DATE"
echo "CSV File: $CSV_FILE"
echo "Output File: $OUTPUT_FILE"
echo ""
echo -e "${CYAN}Complexity Filters:${NC}"
echo "  Min files changed: $MIN_FILES_CHANGED"
echo "  Min lines added: $MIN_ADDITIONS"
echo "  Require tests: $REQUIRE_TESTS"
echo "  Skip docs-only: $SKIP_DOCS_ONLY"
echo "----------------------------------------"

# Extract commit hashes from CSV (skip header)
echo -e "${YELLOW}Loading excluded commits from CSV...${NC}"
declare -A EXCLUDED_COMMITS
while IFS=',' read -r commit_hash status expires_at || [ -n "$commit_hash" ]; do
    # Skip header line
    if [ "$commit_hash" = "commit_hash" ]; then
        continue
    fi
    # Trim whitespace and store commit hash
    commit_hash=$(echo "$commit_hash" | tr -d '[:space:]')
    if [ -n "$commit_hash" ]; then
        EXCLUDED_COMMITS["$commit_hash"]=1
    fi
done < "$CSV_FILE"

echo "Loaded ${#EXCLUDED_COMMITS[@]} commits to exclude"

# Fetch merged PRs from the repository
echo -e "${YELLOW}Fetching merged PRs from $OWNER/$REPO...${NC}"

# Get all merged PRs with their details
# Using gh api to get PRs with base commit info
PAGE=1
PER_PAGE=100
TOTAL_PRS=0
FILTERED_PRS=0
SKIPPED_CSV=0
SKIPPED_DATE=0
SKIPPED_EASY=0

# Function to check if PR is "easy" based on labels, files, and changes
check_pr_complexity() {
    local pr_number="$1"

    # Fetch detailed PR info including labels and file changes
    local pr_details
    pr_details=$(gh api "repos/$OWNER/$REPO/pulls/$pr_number" 2>/dev/null) || return 1

    # Check for easy labels
    local labels
    labels=$(echo "$pr_details" | jq -r '.labels[].name' 2>/dev/null | tr '[:upper:]' '[:lower:]')
    if echo "$labels" | grep -qiE "$EASY_LABELS"; then
        echo "SKIP_LABEL"
        return 0
    fi

    # Get additions and changed files count from PR details
    local additions deletions changed_files
    additions=$(echo "$pr_details" | jq -r '.additions // 0')
    deletions=$(echo "$pr_details" | jq -r '.deletions // 0')
    changed_files=$(echo "$pr_details" | jq -r '.changed_files // 0')

    # Check minimum files changed
    if [ "$changed_files" -lt "$MIN_FILES_CHANGED" ]; then
        echo "SKIP_FEW_FILES"
        return 0
    fi

    # Check minimum additions
    if [ "$additions" -lt "$MIN_ADDITIONS" ]; then
        echo "SKIP_FEW_ADDITIONS"
        return 0
    fi

    # Fetch the list of files changed in this PR
    local files_json
    files_json=$(gh api "repos/$OWNER/$REPO/pulls/$pr_number/files" 2>/dev/null) || return 1

    local filenames
    filenames=$(echo "$files_json" | jq -r '.[].filename')

    # Check if all files are documentation
    if [ "$SKIP_DOCS_ONLY" = true ]; then
        local non_doc_files=0
        while IFS= read -r filename; do
            if ! echo "$filename" | grep -qiE "$DOC_PATTERNS"; then
                ((non_doc_files++))
            fi
        done <<< "$filenames"

        if [ "$non_doc_files" -eq 0 ]; then
            echo "SKIP_DOCS_ONLY"
            return 0
        fi
    fi

    # Check if PR includes test files
    if [ "$REQUIRE_TESTS" = true ]; then
        local has_tests=false
        while IFS= read -r filename; do
            if echo "$filename" | grep -qiE "$TEST_PATTERNS"; then
                has_tests=true
                break
            fi
        done <<< "$filenames"

        if [ "$has_tests" = false ]; then
            echo "SKIP_NO_TESTS"
            return 0
        fi
    fi

    # PR passed complexity checks
    echo "PASS:$additions:$deletions:$changed_files"
    return 0
}

# Initialize output file with header
echo "# Filtered PRs for $OWNER/$REPO" > "$OUTPUT_FILE"
echo "# Generated: $(date)" >> "$OUTPUT_FILE"
echo "# Cutoff Date: $CUTOFF_DATE" >> "$OUTPUT_FILE"
echo "# Filters: Min files=$MIN_FILES_CHANGED, Min additions=$MIN_ADDITIONS, Require tests=$REQUIRE_TESTS" >> "$OUTPUT_FILE"
echo "" >> "$OUTPUT_FILE"
printf "%-7s %-12s %-12s %-8s %-6s %-6s %s\n" "PR#" "BASE_COMMIT" "MERGED" "FILES" "+LINES" "-LINES" "TITLE" >> "$OUTPUT_FILE"
echo "------------------------------------------------------------------------------------" >> "$OUTPUT_FILE"

echo ""
echo "Filtered PRs (complex PRs not in CSV, after cutoff date):"
echo "===================================================================================="
printf "%-7s %-12s %-12s %-8s %-6s %-6s %s\n" "PR#" "BASE_COMMIT" "MERGED" "FILES" "+LINES" "-LINES" "TITLE"
echo "------------------------------------------------------------------------------------"

while true; do
    # Fetch PRs page by page
    PRS_JSON=$(gh api "repos/$OWNER/$REPO/pulls?state=closed&per_page=$PER_PAGE&page=$PAGE" 2>/dev/null) || {
        echo -e "${RED}Error fetching PRs from GitHub API${NC}"
        exit 1
    }

    # Check if we got any PRs
    PR_COUNT=$(echo "$PRS_JSON" | jq 'length')

    if [ "$PR_COUNT" -eq 0 ]; then
        break
    fi

    # Process each PR
    while IFS= read -r pr_line; do
        PR_NUMBER=$(echo "$pr_line" | jq -r '.number')
        PR_TITLE=$(echo "$pr_line" | jq -r '.title' | cut -c1-40)
        MERGED_AT=$(echo "$pr_line" | jq -r '.merged_at')
        MERGE_COMMIT_SHA=$(echo "$pr_line" | jq -r '.merge_commit_sha')

        # Skip if not merged
        if [ "$MERGED_AT" = "null" ] || [ "$MERGE_COMMIT_SHA" = "null" ]; then
            continue
        fi

        ((TOTAL_PRS++)) || true

        # Get the TRUE base commit by looking at the merge commit's first parent
        # The merge commit has two parents: [0] = base branch commit, [1] = PR head commit
        BASE_SHA=$(gh api "repos/$OWNER/$REPO/commits/$MERGE_COMMIT_SHA" --jq '.parents[0].sha' 2>/dev/null) || {
            # Fallback: skip this PR if we can't get the base commit
            continue
        }

        # Check if base commit is in excluded list
        SHORT_SHA="${BASE_SHA:0:40}"
        if [ "${EXCLUDED_COMMITS[$SHORT_SHA]}" = "1" ]; then
            ((SKIPPED_CSV++)) || true
            continue
        fi

        # Also check for partial matches (first 7 chars)
        FOUND_EXCLUDED=false
        for excluded_hash in "${!EXCLUDED_COMMITS[@]}"; do
            if [[ "$BASE_SHA" == "$excluded_hash"* ]] || [[ "$excluded_hash" == "$BASE_SHA"* ]]; then
                FOUND_EXCLUDED=true
                break
            fi
        done

        if [ "$FOUND_EXCLUDED" = true ]; then
            ((SKIPPED_CSV++)) || true
            continue
        fi

        # Check if merged before cutoff date (exclude PRs merged on or before cutoff)
        MERGED_EPOCH=$(date -d "$MERGED_AT" +%s 2>/dev/null) || continue

        if [ "$MERGED_EPOCH" -le "$CUTOFF_EPOCH" ]; then
            ((SKIPPED_DATE++)) || true
            continue
        fi

        # Check PR complexity (skip "easy" PRs)
        COMPLEXITY_RESULT=$(check_pr_complexity "$PR_NUMBER")

        if [[ "$COMPLEXITY_RESULT" == SKIP_* ]]; then
            ((SKIPPED_EASY++)) || true
            continue
        fi

        # Extract stats from complexity result (PASS:additions:deletions:files)
        if [[ "$COMPLEXITY_RESULT" == PASS:* ]]; then
            IFS=':' read -r _ PR_ADDITIONS PR_DELETIONS PR_FILES <<< "$COMPLEXITY_RESULT"
        else
            PR_ADDITIONS="?"
            PR_DELETIONS="?"
            PR_FILES="?"
        fi

        # PR passed all filters - print it
        ((FILTERED_PRS++)) || true
        MERGED_DATE=$(date -d "$MERGED_AT" "+%Y-%m-%d" 2>/dev/null)
        OUTPUT_LINE=$(printf "%-7s %-12s %-12s %-8s %-6s %-6s %s" "#$PR_NUMBER" "${BASE_SHA:0:10}" "$MERGED_DATE" "$PR_FILES" "+$PR_ADDITIONS" "-$PR_DELETIONS" "$PR_TITLE")
        echo "$OUTPUT_LINE"
        echo "$OUTPUT_LINE" >> "$OUTPUT_FILE"

    done < <(echo "$PRS_JSON" | jq -c '.[]')

    # Move to next page
    ((PAGE++))

    # Safety limit to avoid infinite loops
    if [ "$PAGE" -gt 100 ]; then
        echo -e "${YELLOW}Warning: Reached page limit (100 pages)${NC}"
        break
    fi
done

echo "===================================================================================="
echo ""
echo -e "${GREEN}Summary:${NC}"
echo "Total merged PRs scanned: $TOTAL_PRS"
echo "PRs matching all filters: $FILTERED_PRS"
echo ""
echo -e "${YELLOW}Exclusion breakdown:${NC}"
echo "  Skipped (base commit in CSV): $SKIPPED_CSV"
echo "  Skipped (merged on/before $CUTOFF_DATE): $SKIPPED_DATE"
echo "  Skipped (too easy - few files/no tests/docs only): $SKIPPED_EASY"

# Append summary to output file
echo "" >> "$OUTPUT_FILE"
echo "------------------------------------------------------------------------------------" >> "$OUTPUT_FILE"
echo "# Summary: $FILTERED_PRS PRs matching filters out of $TOTAL_PRS total" >> "$OUTPUT_FILE"

echo ""
echo -e "${GREEN}Results saved to: $OUTPUT_FILE${NC}"
