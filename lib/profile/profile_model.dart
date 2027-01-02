import 'package:flutter_triple/flutter_triple.dart';
import 'package:quax/client/client.dart';
import 'package:quax/user.dart';

class Profile {
  final UserWithExtra user;
  final List<String> pinnedTweets;

  /// The account is protected and the viewer does not follow it: X shows none of its posts.
  final bool postsHidden;

  Profile(this.user, this.pinnedTweets, {this.postsHidden = false});
}

class ProfileModel extends Store<Profile> {
  final Future<Profile> Function(String id)? loadById;
  final Future<Profile> Function(String screenName)? loadByScreenName;

  ProfileModel({
    this.loadById,
    this.loadByScreenName,
  }) : super(Profile(UserWithExtra(), []));

  Future<void> loadProfileById(String id) async {
    await execute(() async => await (loadById ?? Twitter.getProfileById)(id));
  }

  Future<void> loadProfileByScreenName(String screenName) async {
    await execute(() async => await (loadByScreenName ?? Twitter.getProfileByScreenName)(screenName));
  }
}
