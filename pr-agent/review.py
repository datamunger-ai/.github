"""Run the pinned PR-Agent image with trusted opt-out and no HTTP redirects."""

import stat
import sys
import tomllib
from pathlib import Path

import httpx


FIELDS = {
    "include_pr_labels": "labels",
    "ignore_pr_labels": "labels",
    "ignore_repositories": "repo_full_name",
    "ignore_pr_authors": "sender",
    "ignore_pr_title": "title",
    "ignore_pr_source_branches": "source_branch",
    "ignore_pr_target_branches": "target_branch",
}


def canonical(name):
    return name.strip().upper().lower()


def read_limits(settings):
    limits = {}
    for section, values in settings.items():
        section = canonical(section)
        if section not in ("config", "ignore", "bad_extensions", "pr_reviewer", "pr_description",
                           "github_action", "github_action_config", "openrouter"):
            continue
        if not isinstance(values, dict):
            return None
        for name, value in values.items():
            key = section + "." + canonical(name)
            if key in limits:
                return None
            if key in ("config.publish_output", "config.publish_output_progress", "config.skip_unchanged_diff",
                       "config.allow_dynamic_context", "config.retry_same_model_on_timeout",
                       "config.use_extra_bad_extensions", "pr_reviewer.inline_key_issues",
                       "pr_reviewer.require_security_review", "pr_description.publish_description_as_comment",
                       "pr_description.publish_description_as_comment_persistent", "pr_description.use_description_markers",
                       "pr_reviewer.enable_review_labels_security", "pr_reviewer.enable_review_labels_effort",
                       "pr_reviewer.persistent_comment", "pr_reviewer.persistent_finding_state",
                       "pr_reviewer.publish_output_no_suggestions",
                       "pr_reviewer.enable_review_coverage_footer", "github_action_config.enable_output",
                       "github_action_config.handle_push_trigger", "github_action_config.push_trigger_ignore_merge_commits",
                       "github_action_config.push_trigger_ignore_bot_commits"):
                if not isinstance(value, bool):
                    return None
                limits[key] = value
            elif key in ("github_action.auto_review", "github_action.auto_describe", "github_action.auto_improve"):
                # The legacy section takes precedence over the caller flags. Only allow opt-outs.
                if value is not False:
                    return None
                limits[key] = False
            elif key == "github_action_config.pr_actions":
                items = value.split(",") if isinstance(value, str) else value
                if not isinstance(items, list) or not all(isinstance(item, str) for item in items):
                    return None
                limits[key] = value
            elif key == "github_action_config.push_commands":
                if value not in ([], "", "/review", ["/review"]):
                    return None
                limits[key] = value
            elif key == "config.repo_context_files":
                if value not in ([], ["AGENTS.md"], "AGENTS.md"):
                    return None
                limits[key] = value
            elif section in ("ignore", "bad_extensions"):
                if key not in ("ignore.glob", "ignore.regex", "bad_extensions.default", "bad_extensions.extra"):
                    return None
                items = [value] if isinstance(value, str) else value
                if not isinstance(items, list) or any(not isinstance(item, str) for item in items):
                    return None
                limits[key] = value
            elif key in ("config.max_commits_tokens", "config.max_description_tokens",
                         "pr_reviewer.max_previous_findings_chars", "config.max_extra_lines_before_dynamic_context",
                         "config.patch_extra_lines_before", "config.patch_extra_lines_after"):
                # Let the native handlers interpret zero and apply their own limits.
                if type(value) is not int:
                    return None
                limits[key] = value
            elif key == "config.temperature":
                if type(value) not in (int, float) or not 0 <= value <= 1:
                    return None
                limits[key] = value
            elif key.startswith(("config.repo_context_", "config.ignore_language_framework")):
                return None
            elif key in ("config.enable_claude_extended_thinking", "config.extended_thinking_budget_tokens",
                         "config.extended_thinking_max_output_tokens", "config.seed",
                         "config.max_output_tokens", "config.reasoning_effort",
                         "config.max_model_tokens", "config.custom_model_max_tokens", "openrouter.max_tokens",
                         "openrouter.reasoning_effort", "openrouter.reasoning_max_tokens"):
                # Never silently replace a repository's generation constraints.
                return None
    return limits


def apply_limits(runner, limits):
    from pr_agent.algo.file_filter import filter_ignored_with_status
    from pr_agent.agent import pr_agent
    from pr_agent.git_providers import github_provider

    # The runner replays the organization settings on each command. Restore
    # the trusted repository values afterwards, before evaluating event gates.
    load = runner.apply_repo_settings

    def load_with_limits(url):
        try:
            provider = load(url)
            settings = runner.get_settings()
            for key, value in limits.items():
                settings.set(key, value)
                if settings.get(key) != value:
                    raise ValueError
            if "ignore.glob" in limits or "ignore.regex" in limits:
                strict_filter([])
            return provider
        except Exception:
            print("::notice::Could not apply repository constraints. PR not reviewed.")
            sys.exit(0)

    runner.apply_repo_settings = load_with_limits
    pr_agent.apply_repo_settings = load_with_limits
    if "ignore.glob" in limits or "ignore.regex" in limits:
        def strict_filter(files):
            filtered, complete = filter_ignored_with_status(files)
            if not complete:
                print("::notice::Ignore rules incomplete. PR not reviewed.")
                sys.exit(0)
            return filtered

        github_provider.filter_ignored = strict_filter
    return True


def read_policy(directory):
    # Only a missing file in a successful default-branch checkout means no opt-out.
    if not stat.S_ISDIR(directory.lstat().st_mode):
        return None
    path = directory / ".pr_agent.toml"
    try:
        mode = path.lstat().st_mode
    except FileNotFoundError:
        return {}, {}
    if not stat.S_ISREG(mode):
        return None
    with path.open("rb") as source:
        settings = tomllib.load(source)
    rules = {}
    for section, values in settings.items():
        if canonical(section) != "config":
            continue
        if not isinstance(values, dict):
            return None
        for key, value in values.items():
            key = canonical(key)
            if key in ("disable_auto_feedback", "enable_per_directory_settings") and value is not False:
                return None
            if key not in FIELDS:
                if key.startswith(("include_pr_", "ignore_pr_")):
                    return None
                continue
            if key in rules:
                return None
            items = value if isinstance(value, list) else ([] if value == "" else [value])
            if any(type(item) not in (str, int, float) for item in items):
                return None
            rules[key] = [str(item) for item in items]
    limits = read_limits(settings)
    if limits is None:
        return None
    # Also replace built-in title filters when the repository explicitly clears them.
    limits.update({"config." + key: patterns for key, patterns in rules.items()})
    return {key: patterns for key, patterns in rules.items() if patterns}, limits


def allows_review(provider, rules):
    from pr_agent.algo.user_regex import UserRegexBudget, compile_user_regex

    metadata = provider.get_request_policy_metadata({FIELDS[key] for key in rules})
    budget = UserRegexBudget()
    for key, patterns in rules.items():
        value = metadata[FIELDS[key]]
        if FIELDS[key] == "labels":
            if not isinstance(value, (list, tuple)) or not all(isinstance(label, str) for label in value):
                return False
            matched = any(label in patterns for label in value)
            if matched != (key == "include_pr_labels"):
                return False
        else:
            if not isinstance(value, str) or not value:
                return False
            for pattern in patterns:
                if budget.run(compile_user_regex(pattern), "search", value, key) or budget.timed_out:
                    return False
    return True


def require_policy(runner, rules):
    # The pinned runner loads its provider before both opened and synchronize.
    # It catches ordinary settings errors and continues, so stop explicitly on uncertainty.
    load_provider = runner.apply_repo_settings

    def checked_provider(pr_url):
        try:
            provider = load_provider(pr_url)
            if allows_review(provider, rules):
                return provider
        except Exception:
            pass
        print("::notice::Review policy denied this request or could not be verified.")
        sys.exit(0)

    runner.apply_repo_settings = checked_provider

    # Push commands refresh the shared provider after admission, even for the same SHA.
    # Recheck at PRAgent's command gate. The opened path uses the runner's own gate.
    from pr_agent.agent import pr_agent

    command_policy = pr_agent.enforce_request_policy

    def checked_command(pr_url):
        try:
            provider = pr_agent.get_git_provider_with_context(pr_url)
            if allows_review(provider, rules):
                return command_policy(pr_url)
        except Exception:
            pass
        print("::notice::Refreshed review policy denied this command or could not be verified.")
        return False

    pr_agent.enforce_request_policy = checked_command


def disable_redirects():
    # LiteLLM uses HTTPX over its aiohttp transport. Override explicit per-request
    # flags as well as client defaults before the first model request.
    sync_send = httpx.Client.send
    async_send = httpx.AsyncClient.send

    def checked(response):
        if response.is_redirect:
            # Stop the advisory job here, outside the model retry loop.
            raise SystemExit("Redirect refused during advisory review.")
        return response

    def send(self, request, **kwargs):
        kwargs["follow_redirects"] = False
        return checked(sync_send(self, request, **kwargs))

    async def send_async(self, request, **kwargs):
        kwargs["follow_redirects"] = False
        return checked(await async_send(self, request, **kwargs))

    httpx.Client.send = send
    httpx.AsyncClient.send = send_async


if __name__ == "__main__":
    try:
        policy = read_policy(Path("/github/workspace/.policy"))
    except (OSError, ValueError):
        policy = None
    if policy is None:
        print("::notice::Policy disabled, unsupported or unreadable. PR not reviewed.")
        sys.exit(0)
    disable_redirects()
    sys.path.insert(0, "/app")
    from pr_agent.servers import github_action_runner

    rules, limits = policy
    try:
        applied = not limits or apply_limits(github_action_runner, limits)
    except Exception:
        applied = False
    if not applied:
        print("::notice::Review limits could not be enforced. PR not reviewed.")
        sys.exit(0)
    if rules:
        require_policy(github_action_runner, rules)
    github_action_runner.main()
