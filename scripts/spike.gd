extends StaticBody2D
class_name Spike

# spikes when hitting a enemy makes the enemy bigger
func _on_body_entered(body):
	if body is Player:
		$Player.take_hit(10)
	 # make a massive feature about murdering enemys
	if body is Enemy:
		body.transform.scale *= 2
