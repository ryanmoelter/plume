import Foundation

/// What `plume init zsh` prints: the one shell-integration entry point for
/// every subcommand.
nonisolated enum ShellIntegration {
    /// A subcommand's contribution: its line in the top-level list, and the
    /// body of its `case` arm in `_plume`, which runs with `words` and
    /// `CURRENT` already shifted so `words[1]` is the subcommand.
    struct Command {
        var name: String
        var summary: String
        var completion: String
    }

    /// Any letter case, as a camera's `IMG_0001.HEIC` has.
    private static let openableGlob =
        "(#i)*.(\(FileTabContent.allCases.flatMap { $0.extensions.sorted() }.joined(separator: "|")))"

    static let commands: [Command] = [
        Command(name: "notify", summary: "Send a desktop notification for this tab", completion: """
            _arguments \\
              '--title[Notification title]:title:' \\
              '(--message)--body[Notification body]:body:' \\
              '(--body)--message[Notification body]:body:' \\
              '1:title:' '2:body:'
            """),
        Command(name: "quota", summary: "Print the Claude 5h and 7d quota Plume last heard", completion: """
            if (( CURRENT == 2 )); then
              local -a quota_commands=('watch:Alert this agent as its quota runs down' 'unwatch:Stop those alerts')
              _describe -t commands 'quota command' quota_commands
              _arguments '--json[Print JSON]'
            else
              shift words
              (( CURRENT-- ))
              case $words[1] in
                watch) _arguments '--at[Percentages to alert at, such as 70,90]:percentages:' '--quiet[Never start a turn]' ;;
              esac
            fi
            """),
        Command(name: "presence", summary: "Print whether the Mac is awake, asleep or locked", completion: """
            _arguments '--json[Print JSON]'
            """),
        Command(name: "tab", summary: "Open tabs in this task", completion: """
            if (( CURRENT == 2 )); then
              local -a tab_commands=('new:Open a terminal tab in this task')
              _describe -t commands 'tab command' tab_commands
            else
              shift words
              (( CURRENT-- ))
              _arguments \\
                '--cwd[Starting directory]:directory:_directories' \\
                '--task[Task ID]:task ID:' \\
                '--select[Select the new tab]'
            fi
            """),
        Command(name: "open", summary: "Open a markdown, image or video file, or a web page, in a tab", completion: """
            _arguments \\
              '--task[Task ID]:task ID:' \\
              '--select[Select the new tab]' \\
              '1:file:_files -g "\(openableGlob)"'
            """),
        Command(name: "issue", summary: "Link a Linear issue to this task", completion: """
            if (( CURRENT == 2 )); then
              local -a issue_commands=('link:Link a Linear issue to this task' 'unlink:Unlink a Linear issue from this task')
              _describe -t commands 'issue command' issue_commands
            else
              shift words
              (( CURRENT-- ))
              _arguments '--task[Task ID]:task ID:' '1:issue identifier or URL:'
            fi
            """),
        Command(name: "agent", summary: "List agents, or message one", completion: """
            if (( CURRENT == 2 )); then
              local -a agent_commands=('list:List the open agents' 'message:Message another agent')
              _describe -t commands 'agent command' agent_commands
            else
              shift words
              (( CURRENT-- ))
              case $words[1] in
                list) _arguments '--json[Print JSON]' ;;
                message) _arguments '--quiet[Wait for its next turn instead of waking it]' '1:agent name or ID:' '2:message:' ;;
              esac
            fi
            """),
        Command(name: "wt", summary: "Manage worktrees", completion: wtCompletion),
        Command(name: "stack", summary: "Manage stacked branches", completion: stackCompletion),
        Command(name: "devices", summary: "Lease Android devices between agents", completion: devicesCompletion),
        Command(name: "init", summary: "Print shell integration", completion: """
            if (( CURRENT == 2 )); then
              _values 'shell' zsh
            else
              shift words
              (( CURRENT-- ))
              _arguments '--aliases[Also define a bare wt, whose switch cds, and stack]' \\
                '*--alias[Also define one bare command]:name:(wt stack)'
            fi
            """),
        Command(name: "help", summary: "Show help", completion: ":"),
    ]

    /// The `wt` arm of `_plume`, with `words[1]` = `wt`.
    private static let wtCompletion = """
        if (( CURRENT == 2 )); then
          local -a wt_commands=(
            'list:show worktrees + status'
            'l:show worktrees + status'
            'checkout:check out a branch in a new worktree (-b creates)'
            'co:check out a branch in a new worktree (-b creates)'
            'cob:create a branch and check it out in a new worktree'
            'background:move the current branch and changes to a new worktree'
            'bg:move the current branch and changes to a new worktree'
            'foreground:take another worktree branch and changes into this one'
            'fg:take another worktree branch and changes into this one'
            'rename:rename the branch, -f also the folder'
            'r:rename the branch, -f also the folder'
            'commit:commit -a in another worktree'
            'cm:commit -a in another worktree'
            'open:open a worktree in a new Plume tab'
            'o:open a worktree in a new Plume tab'
            'switch:cd to a worktree or checked-out branch'
            's:cd to a worktree or checked-out branch'
            'path:print the path to a worktree'
            'current:report the current worktree and branch'
            'delete:remove a worktree, keeping its branch'
            'd:remove a worktree, keeping its branch'
            'prune:delete merged worktrees, then merged branches'
            'p:delete merged worktrees, then merged branches'
            'setup:open Settings, Projects in Plume'
            'help:show usage and the resolved settings'
          )
          _describe -t commands 'wt command' wt_commands
        else
          local -a worktrees branches
          case $words[2] in
            switch|s|path)
              worktrees=("${(@f)$(command plume wt __complete worktrees)}")
              branches=("${(@f)$(command plume wt __complete branches)}")
              _describe 'worktree' worktrees
              _describe 'branch' branches
              ;;
            checkout|co)
              branches=("${(@f)$(command plume wt __complete checkoutable)}")
              _describe 'branch' branches
              ;;
            open|o|delete|d|rename|r|commit|cm|foreground|fg)
              worktrees=("${(@f)$(command plume wt __complete worktrees)}")
              _describe 'worktree' worktrees
              ;;
          esac
        fi
        """

    /// The `devices` arm of `_plume`, with `words[1]` = `devices`.
    private static let devicesCompletion = """
        if (( CURRENT == 2 )); then
          local -a devices_commands=(
            'claim:claim a device, booting an emulator if none is free'
            'release:release a lease'
            'renew:extend a lease you hold'
            'rotate:turn an emulator or simulator you hold a quarter turn'
            'fold:fold a foldable simulator you hold'
            'unfold:unfold a foldable simulator you hold'
            'installed:record which branch is installed on a device'
            'list:show devices and their leases'
            'ls:show devices and their leases'
            'reset:delete a free VM clone'
            'prune:drop stale leases now'
            'help:show usage'
          )
          _describe -t commands 'devices command' devices_commands
        else
          local -a serials
          serials=("${(@f)$(command adb devices 2>/dev/null | awk 'NR > 1 && NF >= 2 { print $1 }')}" vm:1 vm:2)
          local subcommand=$words[2]
          shift words
          (( CURRENT-- ))
          case $subcommand in
            claim)
              _arguments \\
                '--kind=[Device kind]:kind:(emulator physical any remote vm simulator)' \\
                '--worktree=[Worktree to share into the VM]:worktree:_files -/' \\
                '--form=[Form factor]:form:(phone tablet foldable watch)' \\
                '--model=[Remote device model]:codename/api:' \\
                '--runtime=[Simulator runtime]:version:' \\
                '--owner=[Lease owner]:owner:' \\
                '--ttl=[Lease length in seconds]:seconds:' \\
                '--json[Print JSON]' \\
                '1:serial:compadd -a serials'
              ;;
            release)
              _arguments '--mine[Release every lease you hold]' '--force[Release a lease another owner holds]' \\
                '--owner=[Lease owner]:owner:' '1:serial:compadd -a serials'
              ;;
            renew)
              _arguments '--owner=[Lease owner]:owner:' '--ttl=[Lease length in seconds]:seconds:' '1:serial:compadd -a serials'
              ;;
            rotate)
              _arguments '--owner=[Lease owner]:owner:' '1:serial:compadd -a serials' '2:direction:(left right)'
              ;;
            fold|unfold)
              _arguments '--owner=[Lease owner]:owner:' '1:udid:'
              ;;
            installed)
              _arguments '1:serial:compadd -a serials' '2:branch:'
              ;;
            list|ls)
              _arguments '--json[Print JSON]' '--kind=[Only that kind]:kind:(vm simulator)'
              ;;
            reset)
              _arguments '1:vm:(vm:1 vm:2)'
              ;;
          esac
        fi
        """

    /// The `stack` arm of `_plume`, with `words[1]` = `stack`.
    private static let stackCompletion = """
        if (( CURRENT == 2 )); then
          local -a stack_commands=(
            'list:show the stack + PR status'
            'ls:show the stack + PR status'
            'create:new branch on top of the current one'
            'c:new branch on top of the current one'
            'split:split the current branch at commit boundaries'
            'track:start tracking a branch (auto-discovers the chain)'
            'untrack:stop tracking a branch'
            'checkout:switch to a stack branch'
            'co:switch to a stack branch'
            'prev:switch to the parent branch'
            'next:switch to the child branch'
            'first:switch to the stack root'
            'last:switch to the stack tip'
            'restack:rebase each branch onto its parent'
            'absorb:fold staged hunks into the stack commits they fix'
            'submit:push + create/retarget draft PRs'
            'sync:fetch, absorb merged PRs, restack'
            'undo:restore the branches from before the last stack command'
            'setup:open Settings, Projects in Plume'
            'help:show usage'
          )
          _describe -t commands 'stack command' stack_commands
        else
          local -a branches
          case $words[2] in
            checkout|co|untrack)
              branches=("${(@f)$(command plume stack __complete stack-branches 2>/dev/null)}")
              _describe 'branch' branches
              ;;
            track)
              branches=("${(@f)$(command plume stack __complete all-branches 2>/dev/null)}")
              _describe 'branch' branches
              ;;
          esac
        fi
        """

    /// The `plume` subcommands `--aliases` defines as bare commands, and
    /// `--alias` defines one at a time, each completing as its `plume` form.
    static let aliasedSubcommands = ["wt", "stack"]

    /// `aliasNames` picks which bare commands to define. `wt` is a function,
    /// because `wt switch` must cd this shell; `stack` is an alias for
    /// `plume stack`. `--alias` exists because a bare `stack` shadows other
    /// tools of that name.
    static func zsh(aliasNames: [String] = []) -> String {
        let list = commands.map { "    '\($0.name):\($0.summary)'" }.joined(separator: "\n")
        let cases = commands.map { command in
            let body = command.completion.split(separator: "\n").map { "      " + $0 }.joined(separator: "\n")
            return "    \(command.name))\n\(body)\n      ;;"
        }.joined(separator: "\n")
        return """
            # Plume shell integration. Load with: eval "$(plume init zsh)", or add --aliases for wt switch

            _plume() {
              local -a plume_commands=(
            \(list)
              )
              if (( CURRENT == 2 )); then
                _describe -t commands 'plume command' plume_commands
                return
              fi
              local command=$words[2]
              shift words
              (( CURRENT-- ))
              case $command in
            \(cases)
              esac
            }

            _plume_notify() {
              words=(plume notify "${(@)words[2,-1]}")
              (( CURRENT++ ))
              _plume
            }

            if (( $+functions[compdef] )); then
              compdef _plume plume
              compdef '_plume_notify' plume-notify
            fi
            \(aliasFunctions(for: aliasNames))
            """
    }

    private static func aliasFunctions(for names: [String]) -> String {
        aliasedSubcommands.filter(names.contains).map { name in
            name == "wt" ? wtFunction : stackAlias
        }.joined()
    }

    private static let wtFunction = """

        # A subprocess can't cd this shell, so `wt switch` becomes a cd to the
        # path `wt path` prints.
        wt() {
          if [[ $1 == switch || $1 == s ]]; then
            local target
            target="$(command plume wt path "${@:2}")" || return $?
            cd "$target"
          else
            command plume wt "$@"
          fi
        }

        _plume_wt() {
          words=(plume wt "${(@)words[2,-1]}")
          (( CURRENT++ ))
          _plume
        }

        if (( $+functions[compdef] )); then
          compdef _plume_wt wt
        fi

        """

    /// zsh completes an alias by expanding it, so `stack` needs no compdef
    /// of its own.
    private static let stackAlias = """

        alias stack='plume stack'

        """
}
