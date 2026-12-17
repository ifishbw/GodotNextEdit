extends CharacterBody2D
class_name Enemy

var player_obj : Player
@export var speed = 300.0
@export var lunge_range = 100.0
@onready var lunge_time = $LungeTime
@export var lunge_speed = 500.0
@onready var sprite_2d = $Sprite2D



var lunged := false

func _ready():
	player_obj = get_parent().get_node("Player")
	if is_instance_valid(player_obj):
		print("Enemy ready")
	else:
		push_error("Player not found in scene")
	lunged = position.x - player_obj.position.x < lunge_range

func relation_to_player() -> int:
	return int(sign( player_obj.position.x - position.x))

func _process(delta):
	if velocity.x >0:
		sprite_2d.flip_h = false
	else:
		sprite_2d.flip_h = true

func _physics_process(delta):
	
	# Need to make the enemy move towards the player
	# if within lunge distance it pauses and lunges
	
	# if the Player enters the lunge range then it will stop and start the timer 
	# if the player is in the lunge range but was already there then nothing
	
	# approach
	if lunge_time.is_stopped():
		if position.x - player_obj.position.x < lunge_range:
			if lunged == false: #entered Range
				lunge_time.start()
				velocity.x = 0
				
		else:
			velocity.x = relation_to_player() * speed
			lunged = false
	move_and_slide()

	# and when it collides with the player, it will damage the player
func _on_CollisionShape2D_body_entered(body):
	if body == player_obj:
		player_obj.take_hit(10)

func _on_lunge_time_timeout():
	lunge_time.stop()
	velocity.x = relation_to_player() * lunge_speed
	print(velocity.x)
