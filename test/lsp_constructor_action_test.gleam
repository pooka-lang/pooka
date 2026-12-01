import tools/lsp/constructor_action

pub fn generates_constructor_for_uninitialized_fields_test() {
  let source =
    "module creature\n\nclass Creature {\n  let name: String\n  let age: Int\n  let alive: Bool = True\n}\n"
  let assert Ok(#(_, _, text)) =
    constructor_action.edit("src/creature.pooka", source, 40)
  assert text
    == "\n  new(name: String, age: Int) {\n    self.name = name\n    self.age = age\n  }\n"
}

pub fn leaves_existing_constructors_alone_test() {
  let source =
    "module creature\n\nclass Creature {\n  let name: String\n  new(name: String) { self.name = name }\n}\n"
  assert constructor_action.edit("src/creature.pooka", source, 36) == Error(Nil)
}

pub fn leaves_concise_classes_alone_test() {
  let source = "module creature\n\nclass Creature(name: String)\n"
  assert constructor_action.edit("src/creature.pooka", source, 25) == Error(Nil)
}
