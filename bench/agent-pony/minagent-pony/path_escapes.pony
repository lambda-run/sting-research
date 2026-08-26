primitive PathEscapes
  """
  R7.1: honor the advertised "relative path" contract for the file
  tools — reject absolute paths and any ".." component BEFORE joining
  to the working directory, so a fleet agent cannot reach a sibling's
  workdir. bash stays unconfined by design. Pure, testable offline; the
  enforcement lives in the `Agent` tool dispatch.
  """

  fun apply(path: String): Bool =>
    """
    True when the path must be rejected: absolute, or containing a
    ".." component. Components are split on '/', so "..foo" and "foo.."
    are legitimate names.
    """
    if path.at("/", 0) then return true end
    for component in path.split_by("/").values() do
      if component == ".." then return true end
    end
    false
