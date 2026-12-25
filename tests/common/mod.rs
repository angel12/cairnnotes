use cairn::{CanvasChange, edit_canvas};

pub fn move_card(source: &str, id: &str, x: i32, y: i32) -> String {
    edit_canvas(
        source,
        CanvasChange::Move {
            id: id.into(),
            x,
            y,
        },
    )
    .unwrap()
}
