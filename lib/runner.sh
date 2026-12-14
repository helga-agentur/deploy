# Helpers of bin/deploy and bin/notify, which run on the GitHub runner or a
# developer machine. Sourced, never run on its own.

say() {
  echo "$*"
}

# Records a value for bin/notify in the state file.
state_set() {
  printf '%s=%q\n' "$1" "$2" >>"$state_file"
}

# Stops with a message that GitHub shows as an error, and keeps it for the
# Slack message. Only ever called in the main shell, never inside $( ).
fail() {
  echo "::error::$*"
  state_set reason "$*"
  exit 1
}

# Reads deploy.yml into $config as JSON, with yq (mikefarah) or Ruby's YAML
# library: GitHub's Ubuntu runners have both, macOS has Ruby. Write booleans
# as true and false: Ruby reads YAML 1.1, yq 1.2. Numbers that the two read
# differently (010, 1_000, 1:30) and tags other than !!str are refused under
# Ruby.
#
# A merge key (<<:) has to come first in its map: after other keys, yq and
# Ruby let the merged values win against the YAML spec, and yq is to follow
# the spec one day. It merges anchors only (<<: *a or <<: [*a, *b]): yq drops
# a map written in place, Ruby merges it. Such a file is refused rather than
# read two ways.
load_config() {
  [ -f "$config_file" ] || fail "$config_file is missing in $(pwd)."
  local late_merge odd_merge
  if command -v yq >/dev/null 2>&1 && yq --version 2>&1 | grep -q mikefarah; then
    [ "$(yq ea '[.] | length' "$config_file" 2>/dev/null)" = 1 ] ||
      fail "$config_file must hold one YAML document (a valid one)."
    late_merge=$(yq '[.. | select(tag == "!!map") | keys | .[1:] | .[] | select(. == "<<")] | length' "$config_file") ||
      fail "$config_file is not valid YAML."
    [ "$late_merge" = 0 ] || fail "In $config_file, put each merge key (<<:) first in its map."
    odd_merge=$(yq '[.. | select(tag == "!!map") | to_entries[] | select(.key == "<<") | .value | select(alias == "") |
      select(tag != "!!seq" or ([.[] | select(alias == "")] | length) > 0)] | length' "$config_file") ||
      fail "$config_file is not valid YAML."
    [ "$odd_merge" = 0 ] || fail "In $config_file, merge only anchors: <<: *anchor or <<: [*a, *b]."
    config=$(yq -o=json 'explode(.)' "$config_file" 2>/dev/null) || fail "$config_file is not valid YAML."
  elif command -v ruby >/dev/null 2>&1; then
    config=$(ruby -ryaml -rjson -e '
      begin
        text = File.read(ARGV[0])
        stream = Psych.parse_stream(text)
        if stream.children.size != 1
          warn "documents"
          exit 3
        end
        late = stream.each.any? do |node|
          node.is_a?(Psych::Nodes::Mapping) &&
            node.children.each_slice(2).drop(1).any? { |key, _| key.is_a?(Psych::Nodes::Scalar) && key.value == "<<" }
        end
        if late
          warn "late merge key"
          exit 2
        end
        odd_merge = stream.each.any? do |node|
          node.is_a?(Psych::Nodes::Mapping) &&
            node.children.each_slice(2).any? do |key, value|
              key.is_a?(Psych::Nodes::Scalar) && key.value == "<<" && !value.is_a?(Psych::Nodes::Alias) &&
                !(value.is_a?(Psych::Nodes::Sequence) && value.children.all? { |item| item.is_a?(Psych::Nodes::Alias) })
            end
        end
        if odd_merge
          warn "merge without anchor"
          exit 5
        end
        decimal = /\A[-+]?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][-+]?[0-9]+)?\z|\A0x[0-9a-fA-F]+\z/
        scanner = Psych::ScalarScanner.new(Psych::ClassLoader.new)
        odd = stream.each.any? do |node|
          node.is_a?(Psych::Nodes::Scalar) && ((!node.tag.nil? && node.tag != "tag:yaml.org,2002:str") ||
            (node.plain && node.tag.nil? && node.value !~ decimal &&
              [Integer, Float].any? { |number| scanner.tokenize(node.value).is_a?(number) }))
        end
        if odd
          warn "number"
          exit 4
        end
        puts JSON.generate(YAML.safe_load(text, aliases: true) || {})
      rescue Psych::Exception => e
        warn e.message
        exit 1
      end' "$config_file") || {
      code=$?
      [ "$code" = 5 ] && fail "In $config_file, merge only anchors: <<: *anchor or <<: [*a, *b]."
      [ "$code" = 4 ] && fail "In $config_file, write numbers as plain decimals (10, not 010 or 1_000) and use no tags such as !!int (only !!str)."
      [ "$code" = 3 ] && fail "$config_file must hold one YAML document (a valid one)."
      [ "$code" = 2 ] && fail "In $config_file, put each merge key (<<:) first in its map."
      fail "$config_file is not valid YAML."
    }
  else
    fail "Reading $config_file needs yq (mikefarah) or ruby."
  fi
  jq -e 'type == "object"' <<<"$config" >/dev/null || fail "$config_file holds no settings."
}

# Sets repository, sha, ref_name and ref_type: from GitHub Actions, or from
# the checkout on a developer machine.
resolve_ref() {
  repository=${GITHUB_REPOSITORY:-}
  sha=${GITHUB_SHA:-}
  ref_name=${GITHUB_REF_NAME:-}
  ref_type=${GITHUB_REF_TYPE:-}
  if [ -z "$sha" ]; then
    sha=$(git rev-parse HEAD) || fail "No commit to release here."
    # Of several tags on the commit, a stable one first, then a pre-release.
    local tags
    tags=$(git tag --points-at HEAD 2>/dev/null || true)
    ref_name=$(grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' <<<"$tags" | head -n 1 || true)
    [ -n "$ref_name" ] || ref_name=$(grep -E '^v[0-9]+\.[0-9]+\.[0-9]+-' <<<"$tags" | head -n 1 || true)
    [ -n "$ref_name" ] || ref_name=$(head -n 1 <<<"$tags")
    if [ -n "$ref_name" ]; then
      ref_type=tag
    else
      ref_name=$(git rev-parse --abbrev-ref HEAD)
      ref_type=branch
    fi
  fi
  if [ -z "$repository" ]; then
    # The last two parts of the address: owner/name, from git@github.com:o/r,
    # ssh://git@github.com/o/r or https://user:token@github.com/o/r alike.
    repository=$(git remote get-url origin 2>/dev/null | sed -E 's#/+$##; s#\.git$##; s#^.*[:/]([^/:]+/[^/:]+)$#\1#') || true
  fi
  # Never print a name that fails the check: it may hold a token.
  [[ $repository =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] ||
    fail "The repository's name could not be read (owner/name) from GITHUB_REPOSITORY or the remote origin."
}
