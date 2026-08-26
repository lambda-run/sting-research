use "files"

primitive MemLine
  """
  The "[mem] Rss ... | Pss ..." diagnostic line, read from
  /proc/self/smaps_rollup
  (whole-process numbers; in fleet mode each agent logs the line for
  its own finish time, and the fleet logs one final line).
  """

  fun apply(auth: AmbientAuth): (String | None) =>
    """
    The formatted line, or None when procfs is unavailable. procfs
    files stat as size 0, so read a fixed chunk rather than f.size().
    """
    try
      let f =
        OpenFile(FilePath(FileAuth(auth), "/proc/self/smaps_rollup")) as File
      let text: String = f.read_string(65536)
      f.dispose()
      var rss = ""
      var pss = ""
      for line in text.split_by("\n").values() do
        if line.at("Rss:", 0) then rss = line.clone() .> strip() end
        if line.at("Pss:", 0) then pss = line.clone() .> strip() end
      end
      "[mem] " + rss + " | " + pss
    end
