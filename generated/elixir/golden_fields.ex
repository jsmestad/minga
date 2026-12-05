defmodule Minga.Protocol.GoldenFields do
  @moduledoc """
  Generated golden-fixture field metadata.

  Generated from `docs/protocol_schema.toml` by `mix protocol.gen`. Do not edit by hand.
  """

  @units %{
    "GuiActMenuFields" => [
      {"visible", "Visible", :scalar},
      {"offer_id", "OfferID", :scalar},
      {"role", "Role", :scalar},
      {"bound_keys", "BoundKeys", :scalar},
      {"anchor_row", "AnchorRow", :scalar},
      {"anchor_column", "AnchorColumn", :scalar},
      {"selected", "Selected", :scalar},
      {"title", "Title", :string},
      {"query", "Query", :string},
      {"lead", "Lead",
       {:array,
        {:struct,
         [
           {"id", "ID", :scalar},
           {"key", "Key", :string},
           {"label", "Label", :string},
           {"hint", "Hint", :string},
           {"detail", "Detail", :string},
           {"section", "Section", :string},
           {"destructive", "Destructive", :scalar}
         ]}}},
      {"rows", "Rows",
       {:array,
        {:struct,
         [
           {"id", "ID", :scalar},
           {"key", "Key", :string},
           {"label", "Label", :string},
           {"hint", "Hint", :string},
           {"detail", "Detail", :string},
           {"section", "Section", :string},
           {"destructive", "Destructive", :scalar}
         ]}}}
    ],
    "GuiAgentChatComposerHints" => [
      {"hints", "Hints",
       {:array, {:struct, [{"keys", "Keys", :string}, {"action", "Action", :string}]}}}
    ],
    "GuiAgentChatContinueTarget" => [
      {"session_id", "SessionID", :string},
      {"request_id", "RequestID", :string}
    ],
    "GuiAgentChatConversationTitle" => [{"title", "Title", :string}],
    "GuiAgentChatDraftAttachments" => [{"count", "Count", :scalar}, {"offer", "Offer", :scalar}],
    "GuiAgentChatHeader" => [{"visible", "Visible", :scalar}, {"status", "Status", :scalar}],
    "GuiAgentChatLifecycle" => [
      {"kind", "Kind", :scalar},
      {"reason", "Reason", :string},
      {"remedy", "Remedy", :scalar},
      {"action_label", "ActionLabel", :string},
      {"key_hint", "KeyHint", :string},
      {"headline", "Headline", :string},
      {"note", "Note", :string}
    ],
    "GuiAgentChatPromptPresentation" => [{"generation", "Generation", :scalar}],
    "GuiAgentChatQueueTarget" => [
      {"session_id", "SessionID", :string},
      {"request_id", "RequestID", :string},
      {"sequence", "Sequence", :scalar}
    ],
    "GuiAgentQueueFields" => [
      {"visible", "Visible", :scalar},
      {"focused", "Focused", :scalar},
      {"workspace_id", "WorkspaceID", :scalar},
      {"record_id", "RecordID", :string},
      {"title", "Title", :string},
      {"summary", "Summary", :string},
      {"removed_note", "RemovedNote", :string},
      {"selected_id", "SelectedID", :scalar},
      {"hints", "Hints",
       {:array,
        {:struct,
         [{"action", "Action", :scalar}, {"key", "Key", :string}, {"label", "Label", :string}]}}},
      {"pending", "Pending",
       {:array,
        {:struct,
         [
           {"id", "ID", :scalar},
           {"revision", "Revision", :scalar},
           {"kind", "Kind", :scalar},
           {"label", "Label", :string},
           {"preview", "Preview", :string},
           {"attachment_count", "AttachmentCount", :scalar}
         ]}}},
      {"removed", "Removed",
       {:array,
        {:struct,
         [
           {"id", "ID", :scalar},
           {"revision", "Revision", :scalar},
           {"kind", "Kind", :scalar},
           {"label", "Label", :string},
           {"preview", "Preview", :string},
           {"attachment_count", "AttachmentCount", :scalar}
         ]}}},
      {"empty", "Empty",
       {:struct,
        [
          {"glyph", "Glyph", :string},
          {"title", "Title", :string},
          {"why", "Why", :string},
          {"selected", "Selected", :scalar},
          {"actions", "Actions",
           {:array,
            {:struct,
             [{"id", "ID", :string}, {"key", "Key", :string}, {"label", "Label", :string}]}}}
        ]}}
    ],
    "GuiCompletionFields" => [
      {"visible", "Visible", :scalar},
      {"cursor_row", "CursorRow", :scalar},
      {"cursor_col", "CursorCol", :scalar},
      {"selected_offset", "SelectedOffset", :scalar},
      {"items", "Items",
       {:array,
        {:struct,
         [
           {"kind", "Kind", :scalar},
           {"label", "Label", :string},
           {"detail", "Detail", :string},
           {"id", "ID", :string},
           {"source", "Source", :string},
           {"match_ranges", "MatchRanges",
            {:array, {:struct, [{"start", "Start", :scalar}, {"length", "Length", :scalar}]}}}
         ]}}},
      {"documentation", "Documentation", :string},
      {"selected_item_id", "SelectedItemID", :string},
      {"total_count", "TotalCount", :scalar},
      {"matched_count", "MatchedCount", :scalar},
      {"incomplete", "Incomplete", :scalar},
      {"generation", "Generation", :scalar}
    ],
    "GuiCursorlineFields" => [{"col", "Col", :scalar}, {"bg", "BG", :scalar}],
    "GuiDiagnosticsDrawerFields" => [
      {"offer", "Offer", :scalar},
      {"focused", "Focused", :scalar},
      {"selected_id", "SelectedID", :scalar},
      {"title", "Title", :string},
      {"hints", "Hints",
       {:array, {:struct, [{"key", "Key", :string}, {"label", "Label", :string}]}}},
      {"empty", "Empty",
       {:struct,
        [
          {"glyph", "Glyph", :string},
          {"title", "Title", :string},
          {"why", "Why", :string},
          {"selected", "Selected", :scalar},
          {"actions", "Actions",
           {:array,
            {:struct,
             [{"id", "ID", :string}, {"key", "Key", :string}, {"label", "Label", :string}]}}}
        ]}},
      {"replace_rows", "ReplaceRows", :scalar},
      {"rows", "Rows",
       {:array,
        {:struct,
         [
           {"id", "ID", :scalar},
           {"severity", "Severity", :scalar},
           {"message", "Message", :string},
           {"location", "Location", :string},
           {"producer", "Producer", :string}
         ]}}}
    ],
    "GuiEditTimelineFields" => [
      {"visible", "Visible", :scalar},
      {"viewing_index", "ViewingIndex", :scalar},
      {"entries", "Entries",
       {:array,
        {:struct,
         [
           {"index", "Index", :scalar},
           {"tool_name", "ToolName", :string},
           {"timestamp_delta", "TimestampDelta", :scalar}
         ]}}},
      {"files", "Files",
       {:array,
        {:struct,
         [
           {"path", "Path", :string},
           {"entry_count", "EntryCount", :scalar},
           {"lines_added", "LinesAdded", :scalar},
           {"lines_removed", "LinesRemoved", :scalar},
           {"review_status", "ReviewStatus", :scalar}
         ]}}}
    ],
    "GuiExtensionOverlayFields" => [{"entry_count", "EntryCount", :scalar}],
    "GuiExtensionPanelFields" => [{"panel_count", "PanelCount", :scalar}],
    "GuiFileTreeFields" => [
      {"visible", "Visible", :scalar},
      {"flags", "Flags", :scalar},
      {"status", "Status", :scalar}
    ],
    "GuiFloatPopupFields" => [{"visible", "Visible", :scalar}],
    "GuiFocusOwnerFields" => [
      {"responder", "Responder", :scalar},
      {"surface", "Surface", :scalar},
      {"window_id", "WindowID", :scalar},
      {"generation", "Generation", :scalar}
    ],
    "GuiGitStatusFields" => [
      {"repo_state", "RepoState", :scalar},
      {"syncing", "Syncing", :scalar},
      {"ahead", "Ahead", :scalar},
      {"behind", "Behind", :scalar},
      {"branch", "Branch", :string},
      {"entries", "Entries",
       {:array,
        {:struct,
         [
           {"path_hash", "PathHash", :scalar},
           {"section", "Section", :scalar},
           {"status", "Status", :scalar},
           {"path", "Path", :string}
         ]}}},
      {"toast", "Toast",
       {:struct,
        [
          {"present", "Present", :scalar},
          {"level", "Level", :scalar},
          {"action", "Action", :scalar},
          {"message", "Message", :string},
          {"id", "ID", :scalar}
        ]}},
      {"entry_base_path", "EntryBasePath", :string},
      {"last_commit_message", "LastCommitMessage", :string},
      {"stash_count", "StashCount", :scalar},
      {"terminal_cursor", "TerminalCursor", :scalar},
      {"terminal_collapsed", "TerminalCollapsed", :scalar},
      {"panel_id", "PanelID", :scalar},
      {"commit_target_id", "CommitTargetID", :scalar},
      {"empty", "Empty",
       {:struct,
        [
          {"glyph", "Glyph", :string},
          {"title", "Title", :string},
          {"why", "Why", :string},
          {"selected", "Selected", :scalar},
          {"actions", "Actions",
           {:array,
            {:struct,
             [{"id", "ID", :string}, {"key", "Key", :string}, {"label", "Label", :string}]}}}
        ]}}
    ],
    "GuiGutterAuthorship" => [
      {"kind", "Kind", :scalar},
      {"base_revision", "BaseRevision", :scalar},
      {"revision", "Revision", :scalar}
    ],
    "GuiGutterAuthorshipAdded" => [
      {"authorship_added", "AuthorshipAdded",
       {:array,
        {:struct,
         [
           {"role", "Role", :scalar},
           {"unit", "Unit", :scalar},
           {"first_line", "FirstLine", :scalar},
           {"first_column", "FirstColumn", :scalar},
           {"last_line", "LastLine", :scalar}
         ]}}}
    ],
    "GuiGutterAuthorshipRemoved" => [
      {"authorship_removed", "AuthorshipRemoved",
       {:array,
        {:struct,
         [
           {"role", "Role", :scalar},
           {"unit", "Unit", :scalar},
           {"first_line", "FirstLine", :scalar},
           {"first_column", "FirstColumn", :scalar},
           {"last_line", "LastLine", :scalar}
         ]}}}
    ],
    "GuiGutterConfig" => [
      {"cursor_line", "CursorLine", :scalar},
      {"line_number_style", "LineNumberStyle", :scalar},
      {"line_number_width", "LineNumberWidth", :scalar},
      {"sign_col_width", "SignColWidth", :scalar}
    ],
    "GuiGutterCursorDiagnostic" => [{"message", "Message", :string}],
    "GuiGutterDiagnosticOverview" => [
      {"revision", "Revision", :scalar},
      {"retain", "Retain", :scalar}
    ],
    "GuiGutterDiagnosticOverviewMarks" => [
      {"diagnostic_overview_marks", "DiagnosticOverviewMarks",
       {:array, {:struct, [{"line", "Line", :scalar}, {"severity", "Severity", :scalar}]}}}
    ],
    "GuiGutterEntries" => [
      {"entries", "Entries",
       {:array,
        {:struct,
         [
           {"buf_line", "BufLine", :scalar},
           {"display_type", "DisplayType", :scalar},
           {"sign_type", "SignType", :scalar},
           {"fold_end_line", "FoldEndLine", :scalar},
           {"sign_fg", "SignFG", :scalar},
           {"sign_text", "SignText", :string}
         ]}}}
    ],
    "GuiGutterResident" => [
      {"content_epoch", "ContentEpoch", :scalar},
      {"line_count", "LineCount", :scalar},
      {"retain_overrides", "RetainOverrides", :scalar}
    ],
    "GuiGutterResidentOverrides" => [
      {"resident_overrides", "ResidentOverrides",
       {:array,
        {:struct,
         [
           {"buf_line", "BufLine", :scalar},
           {"display_type", "DisplayType", :scalar},
           {"sign_type", "SignType", :scalar},
           {"fold_end_line", "FoldEndLine", :scalar},
           {"sign_fg", "SignFG", :scalar},
           {"sign_text", "SignText", :string}
         ]}}}
    ],
    "GuiGutterReviewMarks" => [
      {"review_marks", "ReviewMarks",
       {:array, {:struct, [{"row_id", "RowID", :scalar}, {"kind", "Kind", :scalar}]}}}
    ],
    "GuiGutterSepFields" => [{"col", "Col", :scalar}, {"bg", "BG", :scalar}],
    "GuiGutterWindow" => [
      {"window_id", "WindowID", :scalar},
      {"content_row", "ContentRow", :scalar},
      {"content_col", "ContentCol", :scalar},
      {"content_height", "ContentHeight", :scalar},
      {"is_active", "IsActive", :scalar},
      {"content_width", "ContentWidth", :scalar}
    ],
    "GuiHoverPopupFields" => [{"visible", "Visible", :scalar}],
    "GuiMinibufferFields" => [{"visible", "Visible", :scalar}],
    "GuiNotificationsFields" => [
      {"visible", "Visible", :scalar},
      {"notification_count", "NotificationCount", :scalar}
    ],
    "GuiOutputDrawerFields" => [
      {"offer", "Offer", :scalar},
      {"stream_instance", "StreamInstance", :scalar},
      {"focused", "Focused", :scalar},
      {"title", "Title", :string},
      {"level_mask", "LevelMask", :scalar},
      {"subsystem_mask", "SubsystemMask", :scalar},
      {"query", "Query", :string},
      {"selected_id", "SelectedID", :scalar},
      {"follow", "Follow", :scalar},
      {"height_percent", "HeightPercent", :scalar},
      {"replace_rows", "ReplaceRows", :scalar},
      {"first_retained_id", "FirstRetainedID", :scalar},
      {"rows", "Rows",
       {:array,
        {:struct,
         [
           {"id", "ID", :scalar},
           {"level", "Level", :scalar},
           {"subsystem", "Subsystem", :scalar},
           {"ts_secs", "TsSecs", :scalar},
           {"has_source", "HasSource", :scalar},
           {"text", "Text", :string}
         ]}}},
      {"anchor_id", "AnchorID", :scalar},
      {"resume_generation", "ResumeGeneration", :scalar},
      {"scroll_sequence", "ScrollSequence", :scalar}
    ],
    "GuiPickerEmpty" => [
      {"empty", "Empty",
       {:struct,
        [
          {"glyph", "Glyph", :string},
          {"title", "Title", :string},
          {"why", "Why", :string},
          {"selected", "Selected", :scalar},
          {"actions", "Actions",
           {:array,
            {:struct,
             [{"id", "ID", :string}, {"key", "Key", :string}, {"label", "Label", :string}]}}}
        ]}},
      {"list_keys", "ListKeys", :scalar},
      {"hints", "Hints",
       {:array, {:struct, [{"keys", "Keys", :string}, {"word", "Word", :string}]}}}
    ],
    "GuiPickerEnterSelection" => [{"selects", "Selects", :scalar}],
    "GuiPickerHeader" => [
      {"visible", "Visible", :scalar},
      {"selected_index", "SelectedIndex", :scalar},
      {"filtered_count", "FilteredCount", :scalar},
      {"total_count", "TotalCount", :scalar},
      {"has_preview", "HasPreview", :scalar},
      {"title", "Title", :string},
      {"activation_generation", "ActivationGeneration", :scalar},
      {"list_revision", "ListRevision", :scalar}
    ],
    "GuiPickerItems" => [
      {"items", "Items",
       {:array,
        {:struct,
         [
           {"icon_color", "IconColor", :scalar},
           {"flags", "Flags", :scalar},
           {"label", "Label", :string},
           {"description", "Description", :string},
           {"annotation", "Annotation", :string},
           {"match_positions", "MatchPositions", {:array, :scalar}},
           {"activation_id", "ActivationID", :scalar},
           {"status", "Status", :string},
           {"status_tone", "StatusTone", :scalar},
           {"group", "Group", :string},
           {"subgroup", "Subgroup", :string}
         ]}}}
    ],
    "GuiPickerKeys" => [
      {"keys", "Keys",
       {:array,
        {:struct,
         [
           {"codepoint", "Codepoint", :scalar},
           {"modifiers", "Modifiers", :scalar},
           {"preview", "Preview", :scalar}
         ]}}}
    ],
    "GuiPickerLoadStatus" => [{"status", "Status", :scalar}, {"message", "Message", :string}],
    "GuiPickerModePrefix" => [{"text", "Text", :string}],
    "GuiPickerPreviewHeader" => [
      {"visible", "Visible", :scalar},
      {"kind", "Kind", :scalar},
      {"title", "Title", :string}
    ],
    "GuiPickerQuery" => [
      {"text", "Text", :string},
      {"generation", "Generation", :scalar},
      {"acknowledged_edit_seq", "AcknowledgedEditSeq", :scalar}
    ],
    "GuiQuickfixDrawerFields" => [
      {"offer", "Offer", :scalar},
      {"focused", "Focused", :scalar},
      {"selected_id", "SelectedID", :scalar},
      {"current_id", "CurrentID", :scalar},
      {"title", "Title", :string},
      {"hints", "Hints",
       {:array, {:struct, [{"key", "Key", :string}, {"label", "Label", :string}]}}},
      {"replace_rows", "ReplaceRows", :scalar},
      {"rows", "Rows",
       {:array, {:struct, [{"location", "Location", :string}, {"text", "Text", :string}]}}}
    ],
    "GuiSearchStateFields" => [
      {"active", "Active", :scalar},
      {"match_count", "MatchCount", :scalar},
      {"current_index", "CurrentIndex", :scalar},
      {"flags", "Flags", :scalar},
      {"query", "Query", :string},
      {"session_id", "SessionID", :scalar},
      {"acknowledged_edit_seq", "AcknowledgedEditSeq", :scalar},
      {"status", "Status", :scalar}
    ],
    "GuiSidebarsFields" => [
      {"visible", "Visible", :scalar},
      {"sidebar_count", "SidebarCount", :scalar}
    ],
    "GuiSignatureHelpFields" => [{"visible", "Visible", :scalar}],
    "GuiSplitSeparatorsFields" => [
      {"bg", "BG", :scalar},
      {"vertical_count", "VerticalCount", :scalar}
    ],
    "GuiStatusBarCursor" => [
      {"line", "Line", :scalar},
      {"col", "Col", :scalar},
      {"line_count", "LineCount", :scalar}
    ],
    "GuiStatusBarDiagnostics" => [
      {"errors", "Errors", :scalar},
      {"warnings", "Warnings", :scalar},
      {"info", "Info", :scalar},
      {"hints", "Hints", :scalar}
    ],
    "GuiStatusBarFile" => [
      {"icon", "Icon", :string},
      {"icon_color", "IconColor", :scalar},
      {"filename", "Filename", :string},
      {"filetype", "Filetype", :string}
    ],
    "GuiStatusBarGit" => [
      {"branch", "Branch", :string},
      {"added", "Added", :scalar},
      {"modified", "Modified", :scalar},
      {"deleted", "Deleted", :scalar}
    ],
    "GuiStatusBarIdentity" => [
      {"content_kind", "ContentKind", :scalar},
      {"mode", "Mode", :scalar},
      {"flags", "Flags", :scalar}
    ],
    "GuiStatusBarIndent" => [
      {"indent_type", "IndentType", :scalar},
      {"indent_size", "IndentSize", :scalar}
    ],
    "GuiStatusBarLanguage" => [
      {"lsp_status", "LSPStatus", :scalar},
      {"parser_status", "ParserStatus", :scalar}
    ],
    "GuiStatusBarMessage" => [{"text", "Text", :string}],
    "GuiStatusBarMessageActions" => [
      {"message_actions", "MessageActions",
       {:array,
        {:struct, [{"id", "ID", :string}, {"key", "Key", :string}, {"label", "Label", :string}]}}}
    ],
    "GuiStatusBarModeline" => [
      {"format", "Format", :scalar},
      {"left_segments", "LeftSegments",
       {:array,
        {:struct,
         [
           {"name", "Name", :string},
           {"fg", "FG", :scalar},
           {"bg", "BG", :scalar},
           {"attrs", "Attrs", :scalar},
           {"text", "Text", :string},
           {"target", "Target", :string},
           {"drop", "Drop", :scalar},
           {"flags", "Flags", :scalar},
           {"state", "State", :scalar},
           {"compact", "Compact", :string},
           {"key", "Key", :string},
           {"label", "Label", :string}
         ]}}},
      {"right_segments", "RightSegments",
       {:array,
        {:struct,
         [
           {"name", "Name", :string},
           {"fg", "FG", :scalar},
           {"bg", "BG", :scalar},
           {"attrs", "Attrs", :scalar},
           {"text", "Text", :string},
           {"target", "Target", :string},
           {"drop", "Drop", :scalar},
           {"flags", "Flags", :scalar},
           {"state", "State", :scalar},
           {"compact", "Compact", :string},
           {"key", "Key", :string},
           {"label", "Label", :string}
         ]}}}
    ],
    "GuiStatusBarOperation" => [
      {"operation_id", "OperationID", :scalar},
      {"kind", "Kind", :scalar},
      {"status", "Status", :scalar},
      {"flags", "Flags", :scalar},
      {"message", "Message", :string},
      {"queue_position", "QueuePosition", :scalar},
      {"queue_total", "QueueTotal", :scalar},
      {"progress_current", "ProgressCurrent", :scalar},
      {"progress_total", "ProgressTotal", :scalar}
    ],
    "GuiStatusBarPendingKeys" => [{"keys", "Keys", :string}],
    "GuiStatusBarRecording" => [{"macro_register", "MacroRegister", :scalar}],
    "GuiStatusBarReview" => [
      {"path", "Path", :string},
      {"freshness", "Freshness", :scalar},
      {"generation", "Generation", :scalar},
      {"item_id", "ItemID", :string}
    ],
    "GuiStatusBarSelection" => [
      {"selection_mode", "SelectionMode", :scalar},
      {"selection_size", "SelectionSize", :scalar}
    ],
    "GuiSubagentPeekFields" => [
      {"parent_window_id", "ParentWindowID", :scalar},
      {"steps", "Steps",
       {:array,
        {:struct,
         [
           {"entry_id", "EntryID", :scalar},
           {"token", "Token", :string},
           {"label", "Label", :string},
           {"report", "Report", :string}
         ]}}},
      {"panes", "Panes",
       {:array,
        {:struct,
         [
           {"window_id", "WindowID", :scalar},
           {"parent_rect", "ParentRect",
            {:struct,
             [
               {"row", "Row", :scalar},
               {"col", "Col", :scalar},
               {"width", "Width", :scalar},
               {"height", "Height", :scalar}
             ]}},
           {"peek_rect", "PeekRect",
            {:struct,
             [
               {"row", "Row", :scalar},
               {"col", "Col", :scalar},
               {"width", "Width", :scalar},
               {"height", "Height", :scalar}
             ]}},
           {"token", "Token", :string},
           {"parent", "Parent", :string},
           {"title", "Title", :string},
           {"state", "State", :scalar},
           {"elapsed", "Elapsed", :string},
           {"index", "Index", :scalar},
           {"siblings", "Siblings",
            {:array,
             {:struct,
              [
                {"token", "Token", :string},
                {"title", "Title", :string},
                {"state", "State", :scalar}
              ]}}},
           {"brief", "Brief", :string},
           {"result", "Result", :string},
           {"prompt", "Prompt", :string},
           {"cursor_row", "CursorRow", :scalar},
           {"cursor_column", "CursorColumn", :scalar},
           {"flags", "Flags", :scalar},
           {"notice", "Notice", :string}
         ]}}}
    ],
    "GuiSurfaceLayoutPlacements" => [
      {"placements", "Placements",
       {:array,
        {:struct,
         [
           {"surface_id", "SurfaceID", :scalar},
           {"rect", "Rect",
            {:struct,
             [
               {"row", "Row", :scalar},
               {"col", "Col", :scalar},
               {"width", "Width", :scalar},
               {"height", "Height", :scalar}
             ]}},
           {"z", "Z", :scalar},
           {"hit_kind", "HitKind", :scalar}
         ]}}}
    ],
    "GuiTaskReviewFields" => [
      {"window_id", "WindowID", :scalar},
      {"generation", "Generation", :scalar},
      {"offer", "Offer", :scalar},
      {"selected_line", "SelectedLine", :scalar},
      {"closed_groups", "ClosedGroups", {:array, {:struct, [{"line", "Line", :scalar}]}}},
      {"replace_nodes", "ReplaceNodes", :scalar},
      {"nodes", "Nodes",
       {:array,
        {:struct,
         [
           {"id", "ID", :string},
           {"parent_id", "ParentID", :string},
           {"kind", "Kind", :scalar},
           {"line", "Line", :scalar},
           {"flags", "Flags", :scalar},
           {"fields", "Fields",
            {:array,
             {:struct,
              [
                {"role", "Role", :scalar},
                {"state", "State", :scalar},
                {"action", "Action", :scalar},
                {"first_byte", "FirstByte", :scalar},
                {"last_byte", "LastByte", :scalar},
                {"text", "Text", :string}
              ]}}}
         ]}}}
    ],
    "GuiTasksDrawerFields" => [
      {"visible", "Visible", :scalar},
      {"focused", "Focused", :scalar},
      {"name", "Name", :string},
      {"title", "Title", :string},
      {"note", "Note", :string},
      {"counts", "Counts",
       {:array, {:struct, [{"state", "State", :scalar}, {"count", "Count", :scalar}]}}},
      {"hints", "Hints",
       {:array, {:struct, [{"key", "Key", :string}, {"label", "Label", :string}]}}},
      {"rows", "Rows",
       {:array,
        {:struct,
         [
           {"id", "ID", :string},
           {"depth", "Depth", :scalar},
           {"flags", "Flags", :scalar},
           {"state", "State", :scalar},
           {"title", "Title", :string},
           {"words", "Words", :string},
           {"age", "Age", :string},
           {"detail", "Detail", {:array, {:struct, [{"text", "Text", :string}]}}},
           {"actions", "Actions",
            {:array, {:struct, [{"key", "Key", :string}, {"label", "Label", :string}]}}},
           {"approval_offer", "ApprovalOffer", :scalar}
         ]}}},
      {"view", "View", :scalar},
      {"view_title", "ViewTitle", :string},
      {"view_lines", "ViewLines", {:array, {:struct, [{"text", "Text", :string}]}}},
      {"view_offset", "ViewOffset", :scalar},
      {"prompt", "Prompt", :string},
      {"has_empty", "HasEmpty", :scalar},
      {"empty", "Empty",
       {:struct,
        [
          {"glyph", "Glyph", :string},
          {"title", "Title", :string},
          {"why", "Why", :string},
          {"selected", "Selected", :scalar},
          {"actions", "Actions",
           {:array,
            {:struct,
             [{"id", "ID", :string}, {"key", "Key", :string}, {"label", "Label", :string}]}}}
        ]}},
      {"key_offer", "KeyOffer", :scalar}
    ],
    "GuiThemeFields" => [{"color_count", "ColorCount", :scalar}],
    "GuiWhichKeyFields" => [{"visible", "Visible", :scalar}],
    "GuiWindowContentAccessibility" => [
      {"generation", "Generation", :scalar},
      {"cursor_row", "CursorRow", :scalar},
      {"cursor_utf16", "CursorUtf16", :scalar},
      {"selection_ranges", "SelectionRanges",
       {:array,
        {:struct,
         [
           {"row", "Row", :scalar},
           {"start_utf16", "StartUtf16", :scalar},
           {"end_utf16", "EndUtf16", :scalar}
         ]}}},
      {"label", "Label", :string}
    ],
    "GuiWindowContentAnnotations" => [
      {"annotations", "Annotations",
       {:array,
        {:struct,
         [
           {"row", "Row", :scalar},
           {"kind", "Kind", :scalar},
           {"fg", "FG", :scalar},
           {"bg", "BG", :scalar},
           {"text", "Text", :string}
         ]}}}
    ],
    "GuiWindowContentCursorline" => [{"row", "Row", :scalar}, {"bg", "BG", :scalar}],
    "GuiWindowContentDiagnosticRanges" => [
      {"diagnostic_ranges", "DiagnosticRanges",
       {:array,
        {:struct,
         [
           {"start_row", "StartRow", :scalar},
           {"start_col", "StartCol", :scalar},
           {"end_row", "EndRow", :scalar},
           {"end_col", "EndCol", :scalar},
           {"severity", "Severity", :scalar}
         ]}}}
    ],
    "GuiWindowContentDocumentHighlights" => [
      {"document_highlights", "DocumentHighlights",
       {:array,
        {:struct,
         [
           {"start_row", "StartRow", :scalar},
           {"start_col", "StartCol", :scalar},
           {"end_row", "EndRow", :scalar},
           {"end_col", "EndCol", :scalar},
           {"kind", "Kind", :scalar}
         ]}}}
    ],
    "GuiWindowContentFileIdentity" => [
      {"identity", "Identity",
       {:struct,
        [
          {"flags", "Flags", :scalar},
          {"basename", "Basename", :string},
          {"directory", "Directory", :string},
          {"qualifier", "Qualifier", :string}
        ]}}
    ],
    "GuiWindowContentGeometry" => [
      {"window_id", "WindowID", :scalar},
      {"total_rect", "TotalRect",
       {:struct,
        [
          {"row", "Row", :scalar},
          {"col", "Col", :scalar},
          {"width", "Width", :scalar},
          {"height", "Height", :scalar}
        ]}},
      {"content_rect", "ContentRect",
       {:struct,
        [
          {"row", "Row", :scalar},
          {"col", "Col", :scalar},
          {"width", "Width", :scalar},
          {"height", "Height", :scalar}
        ]}},
      {"text_rect", "TextRect",
       {:struct,
        [
          {"row", "Row", :scalar},
          {"col", "Col", :scalar},
          {"width", "Width", :scalar},
          {"height", "Height", :scalar}
        ]}},
      {"gutter_rect", "GutterRect",
       {:struct,
        [
          {"row", "Row", :scalar},
          {"col", "Col", :scalar},
          {"width", "Width", :scalar},
          {"height", "Height", :scalar}
        ]}},
      {"clip_rect", "ClipRect",
       {:struct,
        [
          {"row", "Row", :scalar},
          {"col", "Col", :scalar},
          {"width", "Width", :scalar},
          {"height", "Height", :scalar}
        ]}},
      {"viewport_top", "ViewportTop", :scalar},
      {"viewport_left", "ViewportLeft", :scalar},
      {"viewport_rows", "ViewportRows", :scalar},
      {"viewport_cols", "ViewportCols", :scalar},
      {"viewport_total_lines", "ViewportTotalLines", :scalar},
      {"viewport_visual_row_offset", "ViewportVisualRowOffset", :scalar},
      {"viewport_total_visual_rows", "ViewportTotalVisualRows", :scalar},
      {"line_number_width", "LineNumberWidth", :scalar},
      {"sign_col_width", "SignColWidth", :scalar},
      {"hit_regions", "HitRegions",
       {:array,
        {:struct,
         [
           {"kind", "Kind", :scalar},
           {"rect", "Rect",
            {:struct,
             [
               {"row", "Row", :scalar},
               {"col", "Col", :scalar},
               {"width", "Width", :scalar},
               {"height", "Height", :scalar}
             ]}},
           {"id", "ID", :scalar}
         ]}}}
    ],
    "GuiWindowContentHeader" => [
      {"window_id", "WindowID", :scalar},
      {"flags", "Flags", :scalar},
      {"cursor_row", "CursorRow", :scalar},
      {"cursor_col", "CursorCol", :scalar},
      {"cursor_shape", "CursorShape", :scalar},
      {"scroll_left", "ScrollLeft", :scalar},
      {"content_epoch", "ContentEpoch", :scalar}
    ],
    "GuiWindowContentHiddenRows" => [
      {"hidden_rows", "HiddenRows",
       {:array,
        {:struct, [{"start_row", "StartRow", :scalar}, {"row_count", "RowCount", :scalar}]}}}
    ],
    "GuiWindowContentReviewFrame" => [
      {"frame", "Frame",
       {:struct,
        [
          {"flags", "Flags", :scalar},
          {"title", "Title", :string},
          {"footer", "Footer", :string},
          {"keys", "Keys", :string}
        ]}}
    ],
    "GuiWindowContentReviewSource" => [
      {"source", "Source",
       {:struct,
        [{"ordinal", "Ordinal", :scalar}, {"total", "Total", :scalar}, {"path", "Path", :string}]}}
    ],
    "GuiWindowContentRows" => [
      {"rows", "Rows",
       {:array,
        {:struct,
         [
           {"row_type", "RowType", :scalar},
           {"row_id", "RowID", :scalar},
           {"buf_line", "BufLine", :scalar},
           {"content_hash", "ContentHash", :scalar},
           {"source_lines", "SourceLines", :scalar},
           {"text", "Text", :string},
           {"spans", "Spans",
            {:array,
             {:struct,
              [
                {"start_col", "StartCol", :scalar},
                {"end_col", "EndCol", :scalar},
                {"fg", "FG", :scalar},
                {"bg", "BG", :scalar},
                {"attrs", "Attrs", :scalar},
                {"font_weight", "FontWeight", :scalar},
                {"font_id", "FontID", :scalar}
              ]}}}
         ]}}}
    ],
    "GuiWindowContentScrollPresentation" => [
      {"window_id", "WindowID", :scalar},
      {"flags", "Flags", :scalar},
      {"anchor_top", "AnchorTop", :scalar},
      {"anchor_left", "AnchorLeft", :scalar},
      {"anchor_visual_row_offset", "AnchorVisualRowOffset", :scalar},
      {"visible_start_line", "VisibleStartLine", :scalar},
      {"visible_end_line", "VisibleEndLine", :scalar},
      {"overscan_start_line", "OverscanStartLine", :scalar},
      {"overscan_end_line", "OverscanEndLine", :scalar},
      {"content_epoch", "ContentEpoch", :scalar},
      {"layout_generation", "LayoutGeneration", :scalar},
      {"scroll_seq", "ScrollSeq", :scalar},
      {"horizontal_pan_ack", "HorizontalPanAck", :scalar},
      {"horizontal_pan_limit", "HorizontalPanLimit", :scalar}
    ],
    "GuiWindowContentSearchMatches" => [
      {"search_matches", "SearchMatches",
       {:array,
        {:struct,
         [
           {"row", "Row", :scalar},
           {"start_col", "StartCol", :scalar},
           {"end_col", "EndCol", :scalar},
           {"is_current", "IsCurrent", :scalar}
         ]}}}
    ],
    "GuiWindowContentSelection" => [
      {"type", "Type", :scalar},
      {"start_row", "StartRow", :scalar},
      {"start_col", "StartCol", :scalar},
      {"end_row", "EndRow", :scalar},
      {"end_col", "EndCol", :scalar}
    ],
    "GuiWindowRowsDeltaAccessibility" => [
      {"generation", "Generation", :scalar},
      {"cursor_row", "CursorRow", :scalar},
      {"cursor_utf16", "CursorUtf16", :scalar},
      {"selection_ranges", "SelectionRanges",
       {:array,
        {:struct,
         [
           {"row", "Row", :scalar},
           {"start_utf16", "StartUtf16", :scalar},
           {"end_utf16", "EndUtf16", :scalar}
         ]}}},
      {"label", "Label", :string}
    ],
    "GuiWindowRowsDeltaFileIdentity" => [
      {"identity", "Identity",
       {:struct,
        [
          {"flags", "Flags", :scalar},
          {"basename", "Basename", :string},
          {"directory", "Directory", :string},
          {"qualifier", "Qualifier", :string}
        ]}}
    ],
    "GuiWindowRowsDeltaHeader" => [
      {"window_id", "WindowID", :scalar},
      {"content_epoch", "ContentEpoch", :scalar},
      {"flags", "Flags", :scalar},
      {"cursor_row", "CursorRow", :scalar},
      {"cursor_col", "CursorCol", :scalar},
      {"cursor_shape", "CursorShape", :scalar},
      {"scroll_left", "ScrollLeft", :scalar}
    ],
    "GuiWindowRowsDeltaHiddenRows" => [
      {"hidden_rows", "HiddenRows",
       {:array,
        {:struct, [{"start_row", "StartRow", :scalar}, {"row_count", "RowCount", :scalar}]}}}
    ],
    "GuiWindowRowsDeltaReviewFrame" => [
      {"frame", "Frame",
       {:struct,
        [
          {"flags", "Flags", :scalar},
          {"title", "Title", :string},
          {"footer", "Footer", :string},
          {"keys", "Keys", :string}
        ]}}
    ],
    "GuiWindowRowsDeltaReviewSource" => [
      {"source", "Source",
       {:struct,
        [{"ordinal", "Ordinal", :scalar}, {"total", "Total", :scalar}, {"path", "Path", :string}]}}
    ],
    "GuiWindowRowsDeltaRows" => [
      {"rows", "Rows",
       {:array,
        {:struct,
         [
           {"row_type", "RowType", :scalar},
           {"row_id", "RowID", :scalar},
           {"buf_line", "BufLine", :scalar},
           {"content_hash", "ContentHash", :scalar},
           {"source_lines", "SourceLines", :scalar},
           {"text", "Text", :string},
           {"spans", "Spans",
            {:array,
             {:struct,
              [
                {"start_col", "StartCol", :scalar},
                {"end_col", "EndCol", :scalar},
                {"fg", "FG", :scalar},
                {"bg", "BG", :scalar},
                {"attrs", "Attrs", :scalar},
                {"font_weight", "FontWeight", :scalar},
                {"font_id", "FontID", :scalar}
              ]}}}
         ]}}}
    ],
    "GuiWindowViewportDeltaAccessibility" => [
      {"generation", "Generation", :scalar},
      {"cursor_row", "CursorRow", :scalar},
      {"cursor_utf16", "CursorUtf16", :scalar},
      {"selection_ranges", "SelectionRanges",
       {:array,
        {:struct,
         [
           {"row", "Row", :scalar},
           {"start_utf16", "StartUtf16", :scalar},
           {"end_utf16", "EndUtf16", :scalar}
         ]}}},
      {"label", "Label", :string}
    ],
    "GuiWindowViewportDeltaFileIdentity" => [
      {"identity", "Identity",
       {:struct,
        [
          {"flags", "Flags", :scalar},
          {"basename", "Basename", :string},
          {"directory", "Directory", :string},
          {"qualifier", "Qualifier", :string}
        ]}}
    ],
    "GuiWindowViewportDeltaHeader" => [
      {"window_id", "WindowID", :scalar},
      {"content_epoch", "ContentEpoch", :scalar},
      {"flags", "Flags", :scalar},
      {"cursor_row", "CursorRow", :scalar},
      {"cursor_col", "CursorCol", :scalar},
      {"cursor_shape", "CursorShape", :scalar},
      {"scroll_left", "ScrollLeft", :scalar}
    ],
    "GuiWindowViewportDeltaHiddenRows" => [
      {"hidden_rows", "HiddenRows",
       {:array,
        {:struct, [{"start_row", "StartRow", :scalar}, {"row_count", "RowCount", :scalar}]}}}
    ],
    "GuiWindowViewportDeltaReviewFrame" => [
      {"frame", "Frame",
       {:struct,
        [
          {"flags", "Flags", :scalar},
          {"title", "Title", :string},
          {"footer", "Footer", :string},
          {"keys", "Keys", :string}
        ]}}
    ],
    "GuiWindowViewportDeltaReviewSource" => [
      {"source", "Source",
       {:struct,
        [{"ordinal", "Ordinal", :scalar}, {"total", "Total", :scalar}, {"path", "Path", :string}]}}
    ],
    "GuiWindowViewportDeltaRows" => [
      {"rows", "Rows",
       {:array,
        {:struct,
         [
           {"row_type", "RowType", :scalar},
           {"row_id", "RowID", :scalar},
           {"buf_line", "BufLine", :scalar},
           {"content_hash", "ContentHash", :scalar},
           {"source_lines", "SourceLines", :scalar},
           {"text", "Text", :string},
           {"spans", "Spans",
            {:array,
             {:struct,
              [
                {"start_col", "StartCol", :scalar},
                {"end_col", "EndCol", :scalar},
                {"fg", "FG", :scalar},
                {"bg", "BG", :scalar},
                {"attrs", "Attrs", :scalar},
                {"font_weight", "FontWeight", :scalar},
                {"font_id", "FontID", :scalar}
              ]}}}
         ]}}}
    ]
  }

  @doc "Ordered `{schema_name, go_name, shape}` field list for a golden decoder unit."
  @spec fields(String.t()) :: [tuple()] | nil
  def fields(unit), do: Map.get(@units, unit)

  @doc "All golden decoder unit names."
  @spec units() :: [String.t()]
  def units, do: Map.keys(@units)
end
