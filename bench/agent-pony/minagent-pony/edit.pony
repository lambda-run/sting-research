primitive Edit
  """
  Exact single-occurrence replacement (UPGRADE.md F6). Pure, so it is
  testable offline; the file plumbing lives in `Agent._run_edit`.
  """

  fun apply(
    content: String,
    old_string: String,
    new_string: String)
    : (String | USize)
  =>
    """
    Return the edited content when `old_string` occurs exactly once in
    `content`, or the occurrence count (0, or N > 1) when the edit is
    rejected. Occurrences are counted by non-overlapping scan, matching
    Go's `strings.Count`; an empty `old_string` counts as 0.
    """
    var count: USize = 0
    var first: USize = 0
    if old_string.size() > 0 then
      var offset: ISize = 0
      while true do
        try
          let found = content.find(old_string where offset = offset)?
          if count == 0 then first = found.usize() end
          count = count + 1
          offset = found + old_string.size().isize()
        else
          break
        end
      end
    end
    if count == 1 then
      content.trim(0, first) + new_string +
        content.trim(first + old_string.size())
    else
      count
    end
