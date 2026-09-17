let read_file path =
  (* chunked read: [in_channel_length] reports 0 for procfs files *)
  let ic = open_in_bin path in
  Fun.protect
    ~finally:(fun () -> close_in_noerr ic)
    (fun () ->
      let buf = Buffer.create 4096 and chunk = Bytes.create 65536 in
      let rec slurp () =
        let n = input ic chunk 0 (Bytes.length chunk) in
        if n > 0 then (
          Buffer.add_subbytes buf chunk 0 n;
          slurp ())
      in
      slurp ();
      Buffer.contents buf)

let write_file path content =
  let oc = open_out_bin path in
  Fun.protect
    ~finally:(fun () -> close_out_noerr oc)
    (fun () -> output_string oc content)

let truncate ~max s =
  if String.length s > max then String.sub s 0 max ^ "...[truncated]" else s

let occurrences ~sub s =
  let n = String.length s and m = String.length sub in
  let matches_at i =
    let rec go k = k = m || (s.[i + k] = sub.[k] && go (k + 1)) in
    go 0
  in
  let rec scan i acc =
    if m = 0 || i + m > n then List.rev acc
    else if matches_at i then scan (i + m) (i :: acc)
    else scan (i + 1) acc
  in
  scan 0 []

let member key = function
  | `Assoc _ as obj -> Yojson.Safe.Util.member key obj
  | _ -> `Null

let string_member key json =
  match member key json with `String s -> s | _ -> ""

let backoff_delay rng ~attempt =
  let base = float_of_int (min (1 lsl min attempt 5) 30) in
  (base /. 2.) +. Random.State.float rng (base /. 2.)
