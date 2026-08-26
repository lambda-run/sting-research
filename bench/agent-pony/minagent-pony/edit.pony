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
    rejected. Occurrences are counted by a non-overlapping left-to-right
    scan (`String.count`); an empty `old_string` counts as 0 by contract,
    so it is guarded out before `count`, which would report a match for it.
    """
    if old_string.size() == 0 then
      return 0
    end
    let n = content.count(old_string)
    if n == 1 then
      recover val content.clone() .> replace(old_string, new_string, 1) end
    else
      n
    end
