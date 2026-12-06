open Core

(** Durable physical inventory for cold history. Journal seals still bind the
    logical chain. A checkpoint is an immutable segment with cold payload
    extents removed. It keeps canonical batches for offline replay. *)
type checkpoint =
  { digest : string
  ; length : int
  }

type retired =
  { segment : int
  ; source_checkpoint : string option
  ; source : checkpoint
  ; manifest : string
  }

type t =
  { destination : string
  ; manifests : string Session_id.Map.t
  ; blobs : String.Set.t
  ; checkpoints : checkpoint Int.Map.t
  ; retired : retired list
  }

val marker : string
val checkpoint_path : checkpoint -> string
val sessions : t -> Session_id.Set.t
val archive_path : workspace:Id.Workspace.t -> relative:string -> string
val encode : t -> workspace:Id.Workspace.t -> string
val decode : string -> workspace:Id.Workspace.t -> (t, Problem.t) Result.t
