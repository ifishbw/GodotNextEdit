extends Node

signal score_changed(new_score: int)

var score := 0
var lives := 3


func add_score(amount: int) -> void:
	score += amount
	score_changed.emit(score)


func lose_life() -> void:
	lives -= 1
