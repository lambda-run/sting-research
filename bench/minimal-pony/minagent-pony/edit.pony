primitive Edit
  """
  Exact single-occurrence replacement (UPGRADE.md F6). Pure: returns the
  edited content, or the occurrence count (0, or N > 1) when the edit is
  rejected.
  """
  fun apply(content: String, old: String, nw: String): (String | USize) =>
    var count: USize = 0
    var first: USize = 0
    if old.size() > 0 then
      var off: ISize = 0
      while true do
        try
          let ix = content.find(old where offset = off)?
          if count == 0 then first = ix.usize() end
          count = count + 1
          off = ix + old.size().isize()
        else
          break
        end
      end
    end
    if count == 1 then
      content.trim(0, first) + nw + content.trim(first + old.size())
    else
      count
    end
