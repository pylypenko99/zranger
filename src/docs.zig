//! Help texts of the commands: ranger's docstrings (shown by
//! :help, :dump_commands and display_command_help).

pub const Doc = struct { []const u8, []const u8 };

pub const classes = [_]Doc{
    .{ "alias",
    \\:alias <newcommand> <oldcommand>
    \\
    \\Copies the oldcommand as newcommand.
    },
    .{ "bulkrename",
    \\:bulkrename [-FLAGS...]
    \\
    \\This command opens a list of selected files in an external editor.
    \\After you edit and save the file, it will generate a shell script
    \\which does bulk renaming according to the changes you did in the file.
    \\
    \\This shell script is opened in an editor for you to review.
    \\After you close it, it will be executed.
    },
    .{ "cd",
    \\:cd [-r] <path>
    \\
    \\The cd command changes the directory.
    \\If the path is a file, selects that file.
    \\The command 'cd -' is equivalent to typing ``.
    \\Using the option "-r" will get you to the real path.
    },
    .{ "chain",
    \\:chain <command1>; <command2>; ...
    \\
    \\Calls multiple commands at once, separated by semicolons.
    },
    .{ "chmod",
    \\:chmod <octal number>
    \\
    \\Sets the permissions of the selection to the octal number.
    \\
    \\The octal number is between 0 and 777. The digits specify the
    \\permissions for the user, the group and others.
    \\
    \\A 1 permits execution, a 2 permits writing, a 4 permits reading.
    \\Add those numbers to combine them. So a 7 permits everything.
    },
    .{ "cmap",
    \\:cmap <keysequence> <command>
    \\
    \\Maps a command to a keysequence in the "console" context.
    \\
    \\Example:
    \\cmap <ESC> console_close
    \\cmap <C-x> console_type test
    },
    .{ "console",
    \\:console [-p N | -s sep] <command>
    \\
    \\Flags:
    \\ -p N   Set position at N index
    \\ -s sep Set position at separator(any char[s] sequence), example '#'
    \\Open the console with the given command.
    },
    .{ "copycmap",
    \\:copycmap <keys> <newkeys1> [<newkeys2>...]
    \\
    \\Copies a "console" keybinding from <keys> to <newkeys>
    },
    .{ "copymap",
    \\:copymap <keys> <newkeys1> [<newkeys2>...]
    \\
    \\Copies a "browser" keybinding from <keys> to <newkeys>
    },
    .{ "copypmap",
    \\:copypmap <keys> <newkeys1> [<newkeys2>...]
    \\
    \\Copies a "pager" keybinding from <keys> to <newkeys>
    },
    .{ "copytmap",
    \\:copytmap <keys> <newkeys1> [<newkeys2>...]
    \\
    \\Copies a "taskview" keybinding from <keys> to <newkeys>
    },
    .{ "cunmap",
    \\:cunmap <keys> [<keys2>, ...]
    \\
    \\Remove the given "console" mappings
    \\
    \\DEPRECATED in favor of uncmap.
    },
    .{ "delete",
    \\:delete
    \\
    \\Tries to delete the selection or the files passed in arguments (if any).
    \\The arguments use a shell-like escaping.
    \\
    \\"Selection" is defined as all the "marked files" (by default, you
    \\can mark files with space or v). If there are no marked files,
    \\use the "current file" (where the cursor is)
    \\
    \\When attempting to delete non-empty directories or multiple
    \\marked files, it will require a confirmation.
    },
    .{ "echo",
    \\:echo <text>
    \\
    \\Display the text in the statusbar.
    },
    .{ "edit",
    \\:edit <filename>
    \\
    \\Opens the specified file in vim
    },
    .{ "eval",
    \\:eval [-q] <python code>
    \\
    \\Evaluates the python code.
    \\`fm' is a reference to the FM instance.
    \\To display text, use the function `p'.
    \\
    \\Examples:
    \\:eval fm
    \\:eval len(fm.directories)
    \\:eval p("Hello World!")
    },
    .{ "filter_inode_type",
    \\:filter_inode_type [dfl]
    \\
    \\Displays only the files of specified inode type. Parameters
    \\can be combined.
    \\
    \\    d display directories
    \\    f display files
    \\    l display links
    },
    .{ "filter_stack",
    \\:filter_stack ...
    \\
    \\Manages the filter stack.
    \\
    \\    filter_stack add FILTER_TYPE ARGS...
    \\    filter_stack pop
    \\    filter_stack decompose
    \\    filter_stack rotate [N=1]
    \\    filter_stack clear
    \\    filter_stack show
    },
    .{ "flat",
    \\:flat <level>
    \\
    \\Flattens the directory view up to the specified level.
    \\
    \\    -1 fully flattened
    \\     0 remove flattened view
    },
    .{ "grep",
    \\:grep <string>
    \\
    \\Looks for a string in all marked files or directories
    },
    .{ "help",
    \\:help
    \\
    \\Display ranger's manual page.
    },
    .{ "jump_non",
    \\:jump_non [-FLAGS...]
    \\
    \\Jumps to first non-directory if highlighted file is a directory and vice versa.
    \\
    \\Flags:
    \\ -r    Jump in reverse order
    \\ -w    Wrap around if reaching end of filelist
    },
    .{ "linemode",
    \\:linemode <mode>
    \\
    \\Change what is displayed as a filename.
    \\
    \\- "mode" may be any of the defined linemodes (see: ranger.core.linemode).
    \\  "normal" is mapped to "filename".
    },
    .{ "load_copy_buffer",
    \\:load_copy_buffer
    \\
    \\Load the copy buffer from datadir/copy_buffer
    },
    .{ "map",
    \\:map <keysequence> <command>
    \\
    \\Maps a command to a keysequence in the "browser" context.
    \\
    \\Example:
    \\map j move down
    \\map J move down 10
    },
    .{ "mark_tag",
    \\:mark_tag [<tags>]
    \\
    \\Mark all tags that are tagged with either of the given tags.
    \\When leaving out the tag argument, all tagged files are marked.
    },
    .{ "meta",
    \\:meta <key> [<value>]
    \\
    \\Change metadata of a file.  Deletes the key if value is empty.
    },
    .{ "mkdir",
    \\:mkdir <dirname>
    \\
    \\Creates a directory with the name <dirname>.
    },
    .{ "narrow",
    \\:narrow
    \\
    \\Show only the files selected right now. If no files are selected,
    \\disable narrowing.
    \\
    \\To disable narrow mode when selection is still active, use the
    \\:unnarrow command.
    },
    .{ "paste_ext",
    \\:paste_ext
    \\
    \\Like paste but tries to rename conflicting files so that the
    \\file extension stays intact (e.g. file_.ext).
    },
    .{ "pmap",
    \\:pmap <keysequence> <command>
    \\
    \\Maps a command to a keysequence in the "pager" context.
    },
    .{ "prompt_metadata",
    \\:prompt_metadata <key1> [<key2> [<key3> ...]]
    \\
    \\Prompt the user to input metadata for multiple keys in a row.
    },
    .{ "punmap",
    \\:punmap <keys> [<keys2>, ...]
    \\
    \\Remove the given "pager" mappings
    \\
    \\DEPRECATED in favor of unpmap.
    },
    .{ "quit",
    \\:quit
    \\
    \\Closes the current tab, if there's more than one tab.
    \\Otherwise quits if there are no tasks in progress.
    },
    .{ "quit!",
    \\:quit!
    \\
    \\Closes the current tab, if there's more than one tab.
    \\Otherwise force quits immediately.
    },
    .{ "quitall",
    \\:quitall
    \\
    \\Quits if there are no tasks in progress.
    },
    .{ "quitall!",
    \\:quitall!
    \\
    \\Force quits immediately.
    },
    .{ "relink",
    \\:relink <newpath>
    \\
    \\Changes the linked path of the currently highlighted symlink to <newpath>
    },
    .{ "rename",
    \\:rename <newname>
    \\
    \\Changes the name of the currently highlighted file to <newname>
    },
    .{ "rename_append",
    \\:rename_append [-FLAGS...]
    \\
    \\Opens the console with ":rename <current file>" with the cursor positioned
    \\before the file extension.
    \\
    \\Flags:
    \\ -a    Position before all extensions
    \\ -r    Remove everything before extensions
    },
    .{ "reset_previews",
    \\:reset_previews
    \\
    \\Reset the file previews.
    },
    .{ "save_copy_buffer",
    \\:save_copy_buffer
    \\
    \\Save the copy buffer to datadir/copy_buffer
    },
    .{ "scout",
    \\:scout [-FLAGS...] <pattern>
    \\
    \\Swiss army knife command for searching, traveling and filtering files.
    \\
    \\Flags:
    \\ -a    Automatically open a file on unambiguous match
    \\ -e    Open the selected file when pressing enter
    \\ -f    Filter files that match the current search pattern
    \\ -g    Interpret pattern as a glob pattern
    \\ -i    Ignore the letter case of the files
    \\ -k    Keep the console open when changing a directory with the command
    \\ -l    Letter skipping; e.g. allow "rdme" to match the file "readme"
    \\ -m    Mark the matching files after pressing enter
    \\ -M    Unmark the matching files after pressing enter
    \\ -p    Permanent filter: hide non-matching files after pressing enter
    \\ -r    Interpret pattern as a regular expression pattern
    \\ -s    Smart case; like -i unless pattern contains upper case letters
    \\ -t    Apply filter and search pattern as you type
    \\ -v    Inverts the match
    \\
    \\Multiple flags can be combined.  For example, ":scout -gpt" would create
    \\a :filter-like command using globbing.
    },
    .{ "set",
    \\:set <option name>=<python expression>
    \\
    \\Gives an option a new value.
    \\
    \\Use `:set <option>!` to toggle or cycle it, e.g. `:set flush_input!`
    },
    .{ "setinpath",
    \\:setinpath path=<path> <option name>=<python expression>
    \\
    \\Sets an option when in a directory that matches <path>, relative paths can
    \\match multiple directories, for example, ``path=build`` would match a build
    \\directory in any directory. If the <path> contains whitespace it needs to
    \\be quoted and nested quotes need to be backslash-escaped. The "path"
    \\argument can also be named "pattern" to allow for easier switching with
    \\``setinregex``.
    },
    .{ "setinregex",
    \\:setinregex re=<regex> <option name>=<python expression>
    \\
    \\Sets an option when in a specific directory. If the <regex> contains
    \\whitespace it needs to be quoted and nested quotes need to be
    \\backslash-escaped. Special characters need to be escaped if they are
    \\intended to match literally as documented in the ``re`` library
    \\documentation. The "re" argument can also be named "regex" or "pattern,"
    \\which allows for easier switching with ``setinpath``.
    },
    .{ "setintag",
    \\:setintag <tag or tags> <option name>=<option value>
    \\
    \\Sets an option for directories that are tagged with a specific tag.
    },
    .{ "setlocal",
    \\:setlocal is an alias for :setinpath
    },
    .{ "stage",
    \\:stage
    \\
    \\Stage selected files for the corresponding version control system
    },
    .{ "terminal",
    \\:terminal
    \\
    \\Spawns an "x-terminal-emulator" starting in the current directory.
    },
    .{ "tmap",
    \\:tmap <keysequence> <command>
    \\
    \\Maps a command to a keysequence in the "taskview" context.
    },
    .{ "touch",
    \\:touch <fname>
    \\
    \\Creates a file with the name <fname>.
    },
    .{ "trash",
    \\:trash
    \\
    \\Tries to move the selection or the files passed in arguments (if any) to
    \\the trash (following the freedesktop.org trash specification).
    \\The arguments use a shell-like escaping.
    \\
    \\"Selection" is defined as all the "marked files" (by default, you
    \\can mark files with space or v). If there are no marked files,
    \\use the "current file" (where the cursor is)
    \\
    \\When attempting to trash non-empty directories or multiple
    \\marked files, it will require a confirmation.
    },
    .{ "tunmap",
    \\:tunmap <keys> [<keys2>, ...]
    \\
    \\Remove the given "taskview" mappings
    \\
    \\DEPRECATED in favor of untmap.
    },
    .{ "uncmap",
    \\:uncmap <keys> [<keys2>, ...]
    \\
    \\Remove the given "console" mappings
    },
    .{ "unmap",
    \\:unmap <keys> [<keys2>, ...]
    \\
    \\Remove the given "browser" mappings
    },
    .{ "unmark_tag",
    \\:unmark_tag [<tags>]
    \\
    \\Unmark all tags that are tagged with either of the given tags.
    \\When leaving out the tag argument, all tagged files are unmarked.
    },
    .{ "unpmap",
    \\:unpmap <keys> [<keys2>, ...]
    \\
    \\Remove the given "pager" mappings
    },
    .{ "unstage",
    \\:unstage
    \\
    \\Unstage selected files for the corresponding version control system
    },
    .{ "untmap",
    \\:untmap <keys> [<keys2>, ...]
    \\
    \\Remove the given "taskview" mappings
    },
    .{ "yank",
    \\:yank [name|dir|path|name_without_extension]
    \\
    \\Copies the file's name (default), directory or path into both the primary X
    \\selection and the clipboard.
    },
};

pub const actions = [_]Doc{
    .{ "abort",
    \\:abort
    \\
    \\Empty the first queued action.
    },
    .{ "cd",
    \\enter the directory at the given path, remember=True
    },
    .{ "change_mode",
    \\:change_mode <mode>
    \\
    \\Change mode to "visual" (selection) or "normal" mode.
    },
    .{ "copy",
    \\:copy [mode=set]
    \\
    \\Copy the selected items.
    \\Modes are: 'set', 'add', 'remove'.
    },
    .{ "cut",
    \\:cut [mode=set]
    \\
    \\Cut the selected items.
    \\Modes are: 'set, 'add, 'remove.
    },
    .{ "edit_file",
    \\Calls execute_file with the current file and label='editor'
    },
    .{ "enter_bookmark",
    \\Enter the bookmark with the name <key>
    },
    .{ "enter_dir",
    \\Enter the directory at the given path
    },
    .{ "execute_console",
    \\:execute_console [string]
    \\
    \\Execute a command for the console
    },
    .{ "execute_file",
    \\Uses the "rifle" module to open/execute a file
    \\
    \\Arguments are the same as for ranger.ext.rifle.Rifle.execute:
    \\
    \\files: a list of file objects (not strings!)
    \\number: a number to select which way to open the file, in case there
    \\    are multiple choices
    \\label: a string to select an opening method by its label
    \\flags: a string specifying additional options, see `man rifle`
    \\mimetype: pass the mimetype to rifle, overriding its own guess
    },
    .{ "exit",
    \\:exit
    \\
    \\Exit the program.
    },
    .{ "history_go",
    \\Move back and forth in the history
    },
    .{ "mark_files",
    \\A wrapper for the directory.mark_xyz functions.
    \\
    \\Arguments:
    \\all - change all files of the current directory at once?
    \\toggle - toggle the marked-status?
    \\val - mark or unmark?
    },
    .{ "move",
    \\A universal movement method.
    \\
    \\Accepts these parameters:
    \\(int) down, (int) up, (int) left, (int) right, (int) to,
    \\(bool) absolute, (bool) relative, (bool) pages,
    \\(bool) percentage
    \\
    \\to=X is translated to down=X, absolute=True
    \\
    \\Example:
    \\self.move(down=4, pages=True)  # moves down by 4 pages.
    \\self.move(to=2, pages=True)  # moves to page 2.
    \\self.move(to=80, percentage=True)  # moves to 80%
    },
    .{ "notify",
    \\:notify <text>
    \\
    \\Display the text in the statusbar.
    },
    .{ "open_console",
    \\:open_console [string]
    \\
    \\Open the console.
    },
    .{ "paste",
    \\:paste
    \\
    \\Paste the selected items into the current directory or to dest
    \\if provided.
    },
    .{ "read_text_file",
    \\Encoding-aware reading of a text file.
    },
    .{ "redraw_window",
    \\:redraw_window
    \\
    \\Redraw the window.
    },
    .{ "reload_cwd",
    \\:reload_cwd
    \\
    \\Reload the current working directory.
    },
    .{ "renumber_tabs",
    \\:renumber_tabs
    \\
    \\(Force) One-time renumbering of the tabs (like renumber-windows with tmux).
    \\Useful manual override if renumber_tabs_on_tab_close is set to False.
    },
    .{ "reset",
    \\:reset
    \\
    \\Reset the filemanager, clearing the directory buffer, reload rifle config
    },
    .{ "scroll",
    \\Scroll down by <relative> lines
    },
    .{ "scroll_preview",
    \\:scroll_preview <lines>
    \\
    \\Scroll the file preview by <lines> lines.
    },
    .{ "set_bookmark",
    \\Set the bookmark with the name <key> to the current directory
    },
    .{ "set_option",
    \\:set_option <optname>
    \\
    \\Set the value of an option named <optname>.
    },
    .{ "source",
    \\:source <filename>
    \\
    \\Load a config file.
    },
    .{ "tab_shift",
    \\Shift the tab left/right
    \\
    \\Shift the current tab to the left or right by either:
    \\offset - changes the tab number by offset
    \\to - shifts the tab to the specified tab number
    },
    .{ "tab_switch",
    \\Switches to tab of given path, opening a new tab as necessary.
    \\
    \\If path does not exist, it is treated as a directory.
    },
    .{ "tag_add",
    \\:tag_add <character>
    \\
    \\Add a tag <character>. See :tag_toggle for keyword arguments.
    },
    .{ "tag_remove",
    \\:tag_remove <character>
    \\
    \\Remove a tag <character>. See :tag_toggle for keyword arguments.
    },
    .{ "tag_toggle",
    \\:tag_toggle <character>
    \\
    \\Toggle a tag <character>.
    \\
    \\Keyword arguments:
    \\    tag=<character>
    \\    paths=<paths to tag>
    \\    value=<True: add/False: remove/anything else: toggle>
    \\    movedown=<boolean>
    },
    .{ "toggle_option",
    \\:toggle_option <string>
    \\
    \\Toggle a boolean option named <string>.
    },
    .{ "toggle_visual_mode",
    \\:toggle_visual_mode
    \\
    \\Toggle the visual mode (see :change_mode).
    },
    .{ "uncut",
    \\:uncut
    \\
    \\Empty the copy buffer.
    },
    .{ "unset_bookmark",
    \\Delete the bookmark with the name <key>
    },
};

/// The help text of `name` in `list` ("" if it has none).
pub fn find(comptime list: []const Doc, comptime name: []const u8) []const u8 {
    @setEvalBranchQuota(200_000);
    inline for (list) |d| {
        if (comptime std.mem.eql(u8, d[0], name)) return d[1];
    }
    return "";
}

const std = @import("std");
