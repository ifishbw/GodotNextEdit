class_name HealthComponent
extends Node

@onready var progress_bar = $ProgressBar

signal died
signal health_changed(current: int, maximum: int)

@export var max_health := 100
var health := max_health

func _ready():
	progress_bar.value = health
	progress_bar.max_value = max_health
	progress_bar.visible = true


func damage(amount: int) -> void:
	health = max(health - amount, 0)
	health_changed.emit(health, max_health)
	if health == 0:
		died.emit()


func heal(amount: int) -> void:
	health = min(health + amount, max_health)
	health_changed.emit(health, max_health)
