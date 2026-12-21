# Local stand-ins for gt create/modify/sync/submit (no stacks: every branch sits on trunk).
# Anything else falls through to the real gt binary if it is still installed.

function __gt_trunk
    set -l t (git symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null | string replace 'origin/' '')
    test -n "$t"; and echo $t; or echo main
end

# Worktree path where a branch is checked out (empty if none).
function __gt_wt -a branch
    git worktree list --porcelain | awk -v b="branch refs/heads/$branch" '/^worktree /{p=substr($0,10)} $0==b{print p}'
end

# Worktree to operate on branch $b: where it's checked out, or a throwaway one so the
# current checkout is never touched. Fails if a rebase/merge is already in progress there.
function __gt_wt_open -a b
    set -l wt (__gt_wt $b)
    if test -z "$wt"
        set wt (mktemp -d -t gt-sync)
        git worktree add -q $wt $b; or return 1
    else
        for s in rebase-merge rebase-apply MERGE_HEAD
            test -e (git -C $wt rev-parse --path-format=absolute --git-path $s); and return 1
        end
    end
    echo $wt
end

function __gt_wt_close -a wt
    string match -q '*/gt-sync*' -- $wt; and git worktree remove $wt
    return 0
end

# "branch number state mine|other" for the latest PR of each given branch, in ONE GraphQL call
# (paging `gh pr list` took ~5s on the backend repo).
function __gt_latest_prs
    set -l q 'query($owner:String!,$repo:String!){viewer{login} repository(owner:$owner,name:$repo){'
    for i in (seq (count $argv))
        set q "$q b$i: pullRequests(headRefName: \"$(string replace -a '"' '\\"' -- $argv[$i])\", last: 1) {nodes{number state headRefName author{login}}}"
    end
    gh api graphql -F owner='{owner}' -F repo='{repo}' -f query="$q}}" \
        -q '.data.viewer.login as $me|.data.repository[]?.nodes[]?|"\(.headRefName) \(.number) \(.state|ascii_downcase) \(if .author.login==$me then "mine" else "other" end)"'
end

function __gt_yes -a prompt
    read -l -P "$prompt [y/N] " ans
    test "$ans" = y
end

function __gt_yes_default -a prompt
    read -l -P "$prompt (Y/n) " ans
    not string match -qi n -- $ans
end

# gt's "no staged changes" menu. Returns 0 = staged, 2 = picked the extra option, 1 = abort.
function __gt_menu -a extra
    echo "You have no staged changes. What would you like to do?"
    echo "  [a] Commit all file changes (--all)  (default)"
    echo "  [p] Select changes to commit (--patch)"
    test -n "$extra"; and echo "  [n] $extra"
    echo "  [q] Abort this operation"
    read -l -P "> " ans
    switch "$ans"
        case '' a
            git add -A
        case p
            git add -p
        case n
            test -n "$extra"; and return 2
            return 1
        case '*'
            return 1
    end
end

# -a/-u/-p flags, as in gt.
function __gt_stage_flags -a all update patch
    if test -n "$all"
        git add -A
    else if test -n "$update"
        git add -u
    else if test -n "$patch"
        git add -p
    else
        return 1
    end
end

function __gt_nothing_staged
    git diff --cached --quiet
end

function __gt_has_changes
    test -n "$(git status --porcelain)"
end

function gt
    set -l sub $argv[1]
    set -e argv[1]
    switch "$sub"
        case create c
            # gt create <branch> [-m msg]... [-a|-u]
            argparse 'm/message=+' a/all u/update p/patch -- $argv; or return
            if not set -q argv[1]
                echo "usage: gt create <branch> [-m msg] [-a|-u|-p]"
                return 1
            end
            if not __gt_stage_flags "$_flag_all" "$_flag_update" "$_flag_patch"; and __gt_nothing_staged; and __gt_has_changes
                __gt_menu "Create a branch with no commit"
                test $status -eq 1; and return 1
            end
            git switch -c $argv[1]; or return
            if __gt_nothing_staged
                echo "No staged changes; creating a branch with no commit."
                return
            end
            set -l msg
            for m in $_flag_message
                set -a msg -m $m
            end
            git commit $msg

        case modify m
            # gt modify [-c] [-m msg]... [-a|-u] [-e]   (-c = new commit, otherwise amend)
            argparse c/commit 'm/message=+' a/all u/update p/patch e/edit -- $argv; or return
            set -l msg
            for m in $_flag_message
                set -a msg -m $m
            end
            # gt always makes a new commit when the branch has none of its own.
            set -l trunk (__gt_trunk)
            set -l new_commit
            if set -q _flag_commit; or git merge-base --is-ancestor HEAD origin/$trunk 2>/dev/null; or git merge-base --is-ancestor HEAD $trunk 2>/dev/null
                set new_commit 1
            end

            if not __gt_stage_flags "$_flag_all" "$_flag_update" "$_flag_patch"; and __gt_nothing_staged
                if test -n "$new_commit"
                    if not __gt_has_changes
                        echo "ERROR: No changes to commit."
                        return 1
                    end
                    __gt_menu; or return 1
                else if not set -q msg[1] # amend with -m just rewords: no menu, like gt
                    __gt_menu "Just edit the commit message"
                    switch $status
                        case 1
                            return 1
                        case 2
                            set _flag_edit 1
                    end
                end
            end

            if test -n "$new_commit"
                git commit $msg
            else if set -q msg[1]
                git commit --amend $msg
            else if set -q _flag_edit
                git commit --amend
            else
                git commit --amend --no-edit
            end

        case sync
            # gt sync [-f] [-d]
            argparse f/force d/delete-all -- $argv; or return
            set -l trunk (__gt_trunk)
            echo "🌲 Fetching branches from remote..."
            git fetch -q --prune origin; or return

            # Fast-forward trunk; if it diverged, offer to overwrite with remote (gt does the same).
            set -l twt (__gt_wt $trunk)
            set -l before (git rev-parse $trunk)
            if test -n "$twt"
                if not git -C $twt merge --ff-only -q origin/$trunk 2>/dev/null
                    if set -q _flag_force; or begin; echo "WARNING: $trunk could not be fast-forwarded."; __gt_yes_default "Overwrite $trunk with the version from remote?"; end
                        git -C $twt reset --keep origin/$trunk; or return # --keep refuses to clobber local edits
                    end
                end
            else if not git fetch -q origin $trunk:$trunk 2>/dev/null
                if set -q _flag_force; or begin; echo "WARNING: $trunk could not be fast-forwarded."; __gt_yes_default "Overwrite $trunk with the version from remote?"; end
                    git branch -q -f $trunk origin/$trunk
                end
            end
            if test (git rev-parse $trunk) = $before
                echo "$trunk is up to date."
            else
                git merge-base --is-ancestor $before $trunk; and echo "$trunk fast-forwarded to "(git rev-parse $trunk)"."; or echo "$trunk set to "(git rev-parse $trunk)"."
            end

            # Delete branches whose latest PR is merged or closed (gt asks, default yes).
            echo "🧹 Cleaning up branches with merged/closed PRs..."
            set -l open_prs
            for line in (__gt_latest_prs (git for-each-ref --format='%(refname:short)' refs/heads))
                set -l p (string split ' ' -- $line) # branch, number, state
                if test "$p[3]" = open
                    test "$p[4]" = mine; and set -a open_prs $p[1]
                    continue
                end
                test "$p[1]" = "$trunk"; and continue
                git show-ref -q --verify refs/heads/$p[1]; or continue
                set -l wt (__gt_wt $p[1])
                if test -n "$wt"
                    echo "PR #$p[2] for $p[1] is $p[3], but it's checked out in $wt (wt remove it first)."
                else if set -q _flag_delete_all; or set -q _flag_force; or __gt_yes_default "PR #$p[2] for $p[1] is $p[3]. Delete this branch?"
                    git branch -D -q $p[1]; and echo "Deleted branch $p[1] for PR #$p[2]"
                end
            end
            # gt only syncs/restacks branches it tracks. Stand-in: branches with your open PR,
            # plus the current one. Scratch branches and checked-out teammate PRs are left alone.
            set -l cur (git branch --show-current)
            set -l branches
            for b in (git for-each-ref --format='%(refname:short)' refs/heads)
                test "$b" = "$trunk"; and continue
                contains -- $b $open_prs; or test "$b" = "$cur"; and set -a branches $b
            end

            # Pull in remote updates (e.g. a teammate pushed to your branch), like gt.
            echo "🔄 Syncing branches..."
            for b in $branches
                git show-ref -q --verify refs/remotes/origin/$b; or continue
                test (git rev-parse $b) = (git rev-parse origin/$b); and continue
                if git merge-base --is-ancestor $b origin/$b
                    set -l wt (__gt_wt $b)
                    if test -n "$wt"
                        git -C $wt merge -q --ff-only origin/$b
                    else
                        git branch -q -f $b origin/$b
                    end
                    and echo "Synced $b from remote."
                else if not git merge-base --is-ancestor origin/$b $b; and not contains -- (git rev-parse origin/$b) (git reflog show --format=%H $b)
                    # Remote has commits you never had AND you have local ones: same menu as gt.
                    echo "Branch $b was updated remotely but also has unsubmitted local changes."
                    echo "  [r] Reconcile local and remote changes (squash this branch to a single commit)  (default)"
                    echo "  [t] Take the remote version and discard unsubmitted local changes"
                    echo "  [s] Don't sync this branch with remote"
                    read -l -P "> " ans
                    set -l first (git rev-list --reverse $trunk..$b)[1] # gt keeps the first commit's message
                    set -l wt (__gt_wt_open $b); or continue
                    switch "$ans"
                        case '' r
                            if git -C $wt merge -q --no-edit origin/$b >/dev/null 2>&1
                                git -C $wt reset -q --soft (git merge-base $trunk $b)
                                git -C $wt commit -q -C $first; and echo "Synced $b from remote."
                            else
                                git -C $wt merge --abort 2>/dev/null
                                echo "WARNING: $b could not be reconciled (conflicts or uncommitted changes); skipped."
                            end
                        case t
                            git -C $wt reset -q --keep origin/$b; and echo "Synced $b from remote."
                    end
                    __gt_wt_close $wt
                end
            end

            # Restack every branch onto trunk, skipping conflicts. Branches not checked
            # out anywhere are rebased in a throwaway worktree so yours isn't touched.
            echo "🥞 Restacking branches..."
            for b in $branches
                git merge-base --is-ancestor $trunk $b; and continue # already on trunk
                set -l existing (__gt_wt $b)
                if test -n "$existing"; and test -n "$(git -C $existing status --porcelain --untracked-files=no)"
                    echo "WARNING: $b has uncommitted changes in $existing; not restacked."
                    continue
                end
                set -l wt (__gt_wt_open $b); or continue
                if git -C $wt rebase -q $trunk >/dev/null 2>&1
                    echo "Restacked $b on $trunk."
                else
                    git -C $wt rebase --abort 2>/dev/null
                    echo "WARNING: $b could not be restacked cleanly (conflicts). Rebase it on $trunk yourself."
                end
                __gt_wt_close $wt
            end

        case submit s ss
            # Matches your gt setup: no prompts, new PRs are drafts titled from the commit.
            # gt submit [-p] [-e] [-w] [-r a,b] [-v] [-u]; unknown flags go to `gh pr create`.
            argparse -i d/draft p/publish n/no-edit e/edit w/web no-interactive 'r/reviewers=' v/view u/update-only -- $argv; or return
            set -l cur (git branch --show-current)
            set -l trunk (__gt_trunk)
            set -l shas (git rev-list --reverse origin/$trunk..HEAD)
            if not set -q shas[1]
                echo "Nothing to submit!"
                return 0
            end
            # One API call: state, number, url of the branch's latest PR.
            set -l pr (gh pr view $cur --json state,number,url -q '"\(.state) \(.number) \(.url)"' 2>/dev/null | string split ' ')
            set -l url
            test "$pr[1]" = OPEN; and set url $pr[3]
            if test -z "$url"; and set -q _flag_update_only
                echo "Nothing to submit!"
                return 0
            end
            if test -z "$url" # gt asks what to do when the branch's last PR is merged/closed
                set -l old
                set -q pr[1]; and set old "PR #$pr[2] ($(string lower -- $pr[1]))"
                if test -n "$old"
                    echo "PR for $cur has already been merged or closed: $old"
                    if set -q _flag_no_interactive
                        echo "ERROR: Aborting non-interactive submit."
                        return 1
                    end
                    echo "  [d] Delete this branch  (default)"
                    echo "  [q] Abort"
                    echo "  [n] Create a new PR for this branch"
                    read -l -P "> " ans
                    switch "$ans"
                        case '' d
                            git switch $trunk; and git branch -D $cur
                            return
                        case n
                        case '*'
                            return 1
                    end
                end
            end
            git push --force-with-lease --force-if-includes -u origin $cur; or return
            if test -n "$url"
                set -q _flag_publish; and gh pr ready $cur
                set -q _flag_reviewers; and gh pr edit $cur --add-reviewer $_flag_reviewers
                echo $url
            else
                set -l args
                if set -q _flag_web
                    set -a args --web # draft is picked in the browser
                else
                    set -q _flag_publish; or set -a args --draft
                    if not set -q _flag_edit; or set -q _flag_no_edit
                        # Like gt: title = first commit's subject; body = its body, or every
                        # commit's full message (oldest first) when there are several.
                        set -l body "$(git log -1 --format=%b $shas[1])"
                        if set -q shas[2]
                            set -l msgs
                            for s in $shas
                                set -a msgs "$(git log -1 --format=%B $s)"
                            end
                            set body "$(string join \n\n -- $msgs)"
                        end
                        set -a args --title "$(git log -1 --format=%s $shas[1])" --body "$body"
                    end
                end
                set -q _flag_reviewers; and set -a args --reviewer $_flag_reviewers
                gh pr create $args $argv; or return
            end
            set -q _flag_view; and gh pr view $cur --web

        case '*'
            command gt $sub $argv
    end
end
