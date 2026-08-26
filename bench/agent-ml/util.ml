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

let string_member key json =
  match Yojson.Safe.Util.member key json with `String s -> s | _ -> ""
