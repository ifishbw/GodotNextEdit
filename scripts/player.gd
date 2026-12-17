extends CharacterBody2D
class_name Player

const SPEED = 300.0
const JUMP_VELOCITY = -400.0

@onready var health: HealthComponent = $HealthComponent


func _physics_process(delta):
	if not is_on_floor():
		velocity += get_gravity() * delta

	var move_dir = Input.get_axis("ui_left", "ui_right")
	if move_dir:
		velocity.x = move_dir * SPEED
	else:
		velocity.x = move_toward(velocity.x, 0, SPEED)

	move_and_slide()

	if Input.is_action_just_pressed("ui_up"):
		velocity.y = JUMP_VELOCITY



func take_hit(dmg):
	health.damage(dmg)

func heal_player(amount):
	health.heal(amount)
	if health.health == 0:
		queue_free()
