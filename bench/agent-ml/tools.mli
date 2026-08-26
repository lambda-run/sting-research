(** The agent's four tools: the JSON schemas sent with every request and the
    dispatcher that executes a model's tool call.

    Tool results are strings by design — errors are reported back to the model
    as ["error: ..."] text rather than raised, since the model is the party that
    can act on them. *)

type t = Bash | Read | Write | Edit

val of_name : string -> t option

val specs : Yojson.Safe.t
(** The tools array of the request body. Must stay canonically equal to
    [bench/spec/tools.json]; order and wording are part of the contract. *)

val dispatch : cwd:string -> name:string -> args_json:string -> string
(** Execute one tool call. [args_json] is the raw arguments string from the
    model; every outcome, including bad input, is a result string.

    The file tools (read/write/edit) are confined to [cwd] (UPGRADE.md §10
    R7.1): an absolute [path] or one containing a [".."] component is rejected
    with ["error: path escapes working directory: ..."]. bash is unconfined by
    design. *)
