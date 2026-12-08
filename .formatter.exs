declarations = [
  mount: 1,
  render: 1,
  info: 2,
  action: 2,
  macro: 1,
  event: 2,
  async: 2,
  params: 1,
  upload: 2,
  stream: 1,
  attach_html: 1
]

[
  inputs: ["mix.exs", "{lib,test}/**/*.{ex,exs}"],
  locals_without_parens: declarations,
  export: [locals_without_parens: declarations]
]
