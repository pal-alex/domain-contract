declarations = [render: 1, action: 2, event: 2, command: 2, attach_html: 1]

[
  inputs: ["mix.exs", "{lib,test}/**/*.{ex,exs}"],
  locals_without_parens: declarations,
  export: [locals_without_parens: declarations]
]
