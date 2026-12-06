open Core

let wrap
      ?(before_open_in = ignore)
      ?(before_close_output = ignore)
      ?(before_sync = ignore)
      ?(before_pread = fun _ _ -> ())
      ?(after_pread = fun _ _ -> ())
      (Eio.Resource.T (directory, operations), prefix)
  =
  let module Original = (val Eio.Resource.get operations Eio.Fs.Pi.Dir) in
  let module Decorated = struct
    include Original

    let open_in directory ~sw path =
      before_open_in path;
      let (Eio.Resource.T (file, file_operations)) =
        Original.open_in directory ~sw path
      in
      let module Original_read = (val Eio.Resource.get file_operations Eio.File.Pi.Read)
      in
      let module Read = struct
        include Original_read

        let pread file ~file_offset chunks =
          let offset = Optint.Int63.to_int file_offset in
          before_pread path offset;
          let length = Original_read.pread file ~file_offset chunks in
          after_pread path offset;
          length
        ;;
      end
      in
      Eio.Resource.T
        ( file
        , Eio.Resource.handler
            (Eio.Resource.H (Eio.File.Pi.Read, (module Read))
             :: Eio.Resource.bindings file_operations) )
    ;;

    let open_out directory ~sw ~append ~create path =
      let (Eio.Resource.T (file, file_operations)) =
        Original.open_out directory ~sw ~append ~create path
      in
      let module Original_write = (val Eio.Resource.get file_operations Eio.File.Pi.Write)
      in
      let module Write = struct
        include Original_write

        let sync file =
          before_sync path;
          Original_write.sync file
        ;;
      end
      in
      let close file =
        before_close_output path;
        Eio.Resource.get file_operations Eio.Resource.Close file
      in
      Eio.Resource.T
        ( file
        , Eio.Resource.handler
            (Eio.Resource.H (Eio.Resource.Close, close)
             :: Eio.Resource.H (Eio.File.Pi.Write, (module Write))
             :: Eio.Resource.bindings file_operations) )
    ;;
  end
  in
  let wrapped : Eio.Fs.dir_ty Eio.Resource.t =
    Eio.Resource.T
      ( directory
      , Eio.Resource.handler
          (Eio.Resource.H (Eio.Fs.Pi.Dir, (module Decorated))
           :: Eio.Resource.bindings operations) )
  in
  wrapped, prefix
;;
