open Core

type t = string

let of_string value =
  Json.decode (fun () ->
    if
      String.is_empty value
      || String.length value > 96
      || not
           (String.for_all value ~f:(fun c ->
              Char.is_alphanum c || Char.equal c '-' || Char.equal c '_'))
    then
      Json.fail
        Invalid_argument
        "remote authority requires 1..96 ASCII letters, digits, hyphens or underscores";
    value)
;;

let to_string t = t
